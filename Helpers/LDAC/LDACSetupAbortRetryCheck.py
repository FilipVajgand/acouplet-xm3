import os
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

# The headphones can abort a stream that is still being set up: an ABORT that arrives after OPEN
# was accepted but before START. One cause is macOS connecting its own A2DP while LDAC sets up.
# Such an abort must not end LDAC. The probe answers it, then configures and opens the stream
# again on the signaling channel it still holds, once. An abort after START still ends the stream.
#
# This check compiles the probe's own negotiation code against a simulated headset.

source = Path(__file__).with_name("DirectAVDTPSustainedPlaybackProbe.m").read_text()
negotiation = source[: source.index("static BOOL SelfTest(void) {")]
real_send = "static BOOL SendSignal(DirectPlaybackProbe *probe, NSData *packet) {"
assert negotiation.count(real_send) == 1, "SendSignal changed shape; update the setup abort check"
negotiation = negotiation.replace(
    real_send,
    "__attribute__((unused)) static BOOL RealSendSignal(DirectPlaybackProbe *probe, NSData *packet) {",
)
reader = "static NSString *ReadLine(DirectPlaybackProbe *probe,"
assert negotiation.count(reader) == 1, "ReadLine changed shape; update the setup abort check"
negotiation = negotiation.replace(
    reader, "static BOOL SendSignal(DirectPlaybackProbe *probe, NSData *packet);\n\n" + reader
)

headset = r"""
typedef enum { AbortOnce, AbortTwice, AbortAfterStart, AbortBeforeOpen } Scenario;
static Scenario scenario;
static NSMutableData *headsetConfiguration;
static unsigned opensAccepted, abortsSent;
static BOOL startAccepted;

static void HeadsetReply(DirectPlaybackProbe *probe, const uint8_t *bytes, NSUInteger length) {
    [probe.pending appendBytes:bytes length:length];
}

// The responses are the ones a WH-1000XM3 gave in a recorded session.
static BOOL SendSignal(DirectPlaybackProbe *probe, NSData *packet) {
    if (probe.closed || probe.failed || packet.length < 2) return NO;
    const uint8_t *bytes = packet.bytes;
    uint8_t label = bytes[0] >> 4, type = bytes[0] & 3, signal = bytes[1];
    printf("HEADSET_GOT type=%u signal=%02X length=%lu\n", type, signal, (unsigned long)packet.length);
    if (type) return YES;
    uint8_t accept[] = {(uint8_t)((label << 4) | 2), signal};
    switch (signal) {
        case 0x01: {
            const uint8_t reply[] = {accept[0], 0x01, 0x04, 0x08, 0x14, 0x08};
            HeadsetReply(probe, reply, sizeof(reply));
            break;
        }
        case 0x02: {
            const uint8_t sbc[] = {accept[0], 0x02, 0x01, 0x00, 0x07, 0x06, 0x00, 0x00, 0x3F, 0xFF, 0x02, 0x35,
                                   0x04, 0x02, 0x02, 0x00};
            const uint8_t ldac[] = {accept[0], 0x02, 0x01, 0x00, 0x07, 0x0A, 0x00, 0xFF, 0x2D, 0x01, 0x00, 0x00,
                                    0xAA, 0x00, 0x3C, 0x07, 0x04, 0x02, 0x02, 0x00};
            if (packet.length == 3 && bytes[2] == (5 << 2)) HeadsetReply(probe, ldac, sizeof(ldac));
            else HeadsetReply(probe, sbc, sizeof(sbc));
            break;
        }
        case 0x03:
            headsetConfiguration = [[packet subdataWithRange:NSMakeRange(4, packet.length - 4)] mutableCopy];
            HeadsetReply(probe, accept, sizeof(accept));
            break;
        case 0x04: {
            NSMutableData *reply = [NSMutableData dataWithBytes:accept length:sizeof(accept)];
            [reply appendData:headsetConfiguration ?: [NSData data]];
            HeadsetReply(probe, reply.bytes, reply.length);
            if (scenario == AbortBeforeOpen && !abortsSent) {
                abortsSent++;
                const uint8_t abort[] = {0x30, 0x0A, 0x04};
                printf("HEADSET_SENT signal=0A\n");
                HeadsetReply(probe, abort, sizeof(abort));
            }
            break;
        }
        case 0x06:
            opensAccepted++;
            HeadsetReply(probe, accept, sizeof(accept));
            break;
        case 0x07:
            startAccepted = YES;
            HeadsetReply(probe, accept, sizeof(accept));
            break;
        case 0x08:
        case 0x0A:
            HeadsetReply(probe, accept, sizeof(accept));
            break;
        default: {
            const uint8_t reject[] = {(uint8_t)((label << 4) | 1), signal};
            HeadsetReply(probe, reject, sizeof(reject));
        }
    }
    return YES;
}

@interface HeadsetProbe : DirectPlaybackProbe
@end

@implementation HeadsetProbe
// The abort arrives on its own, after the probe has taken the response it was waiting for.
- (void)pollInput {
    [super pollInput];
    if (self.closed || self.failed || self.pending.length) return;
    if (scenario == AbortBeforeOpen) return;
    BOOL due = scenario == AbortAfterStart
        ? startAccepted && !abortsSent
        : self.streamOpened && opensAccepted > abortsSent && abortsSent < (scenario == AbortTwice ? 2 : 1);
    if (!due) return;
    abortsSent++;
    const uint8_t abort[] = {0x30, 0x0A, 0x04};
    printf("HEADSET_SENT signal=0A\n");
    [self.pending appendBytes:abort length:sizeof(abort)];
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        if (argc != 2) return 2;
        if (!strcmp(argv[1], "once")) scenario = AbortOnce;
        else if (!strcmp(argv[1], "twice")) scenario = AbortTwice;
        else if (!strcmp(argv[1], "after-start")) scenario = AbortAfterStart;
        else if (!strcmp(argv[1], "before-open")) scenario = AbortBeforeOpen;
        else return 2;
        HeadsetProbe *probe = [HeadsetProbe new];
        probe.sampleRate = 48000;
        probe.quality = @"auto";
        probe.realCID = 0x40;
        probe.pending = [NSMutableData data];
        probe.raw = [NSMutableData data];
        probe.controlPending = [NSMutableData data];
        probe.hardDeadline = MonotonicTime() + 30;
        printf("SEQUENCE_RESULT %d\n", PlaybackSequence(probe));
    }
    return 0;
}
"""


def run(binary, name):
    """Answers the probe's control waits the way the LDAC session does. The media channel takes
    time to open (73 to 230 ms in recorded sessions), so media-ready goes out only after a delay,
    and not at all once the headset has ended the setup it was meant for."""
    process = subprocess.Popen([str(binary), name], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    lines, buffer, media, deferred = [], b"", 0x41, None
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        timeout = max(0, deferred[1] - time.monotonic()) if deferred else 1
        if not select.select([process.stdout], [], [], timeout)[0]:
            if deferred:
                process.stdin.write(deferred[0].encode() + b"\n")
                process.stdin.flush()
                deferred = None
            continue
        chunk = os.read(process.stdout.fileno(), 65536)
        if not chunk:
            break
        buffer += chunk
        while b"\n" in buffer:
            raw, buffer = buffer.split(b"\n", 1)
            line = raw.decode()
            lines.append(line)
            if line.startswith(("HEADSET_SENT", "STREAM_CLOSED", "CONTROL_FAILED")):
                deferred = None
            if not line.startswith("WAIT_CONTROL "):
                continue
            command = line.split()[1]
            if command == "media-ready":
                deferred = (f"media-ready {media:x} 1000", time.monotonic() + 0.2)
                media += 1
            else:
                process.stdin.write(command.encode() + b"\n")
                process.stdin.flush()
    else:
        process.kill()
        sys.exit(f"The simulated {name} setup did not finish:\n" + "\n".join(lines))
    if process.wait(timeout=30):
        sys.exit(f"The simulated {name} setup exited with {process.returncode}:\n" + "\n".join(lines))
    return lines


def sent(lines, signal):
    return sum(line.startswith(f"HEADSET_GOT type=0 signal={signal} ") for line in lines)


def require(condition, message, lines):
    if not condition:
        sys.exit(message + "\nProbe output:\n" + "\n".join(lines))


with tempfile.TemporaryDirectory(prefix="acouplet-setup-abort-") as directory:
    directory = Path(directory)
    path = directory / "Check.m"
    binary = directory / "check"
    path.write_text(negotiation + headset)
    subprocess.run(
        [
            "xcrun",
            "clang",
            "-isysroot",
            subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip(),
            "-fobjc-arc",
            "-Wno-unused-function",
            "-I",
            str(Path(__file__).parent),
            "-framework",
            "Foundation",
            "-framework",
            "CoreBluetooth",
            "-framework",
            "IOBluetooth",
            str(path),
            "-o",
            str(binary),
        ],
        check=True,
    )

    lines = run(binary, "once")
    require(
        sent(lines, "03") == 2 and sent(lines, "06") == 2,
        "A headset ABORT between OPEN and START ended LDAC setup instead of configuring and opening the stream again.",
        lines,
    )
    require(
        "MEDIA_RESET_REQUIRED CID=0000" in lines and "WAIT_CONTROL media-reset deadline=30s" in lines
        and not any(line.startswith(("RESPONSE_FAILED", "CONTROL_FAILED")) for line in lines),
        "A setup abort after OPEN did not ask for the media channel to be reset, or still reported a fatal failure.",
        lines,
    )
    require(
        "STREAM_CLOSED peerSignal=0A" not in lines and sent(lines, "07") == 1
        and any(line.startswith("START_ACCEPTED") for line in lines) and "SEQUENCE_RESULT 1" in lines,
        "LDAC did not start after retrying an aborted stream setup.",
        lines,
    )

    lines = run(binary, "before-open")
    require(
        sent(lines, "03") == 2 and sent(lines, "06") == 1 and sent(lines, "07") == 1
        and "STREAM_CLOSED peerSignal=0A" not in lines and "SEQUENCE_RESULT 1" in lines
        and not any(line.startswith("WAIT_CONTROL media-reset") for line in lines),
        "A headset ABORT during configuration readback did not retry setup, or asked for a media reset with no media channel.",
        lines,
    )
    require(
        not any(line.startswith(("RESPONSE_FAILED", "CONFIGURATION_VERIFICATION_FAILED", "CONTROL_FAILED")) for line in lines),
        "A retried setup abort still reported a failure the session treats as fatal.",
        lines,
    )

    lines = run(binary, "twice")
    require(
        sent(lines, "06") == 2 and sent(lines, "07") == 0 and "STREAM_CLOSED peerSignal=0A" in lines,
        "A second ABORT during setup did not end LDAC after the single retry.",
        lines,
    )

    lines = run(binary, "after-start")
    require(
        sent(lines, "03") == 1 and sent(lines, "06") == 1 and "STREAM_CLOSED peerSignal=0A" in lines,
        "An ABORT after START set the stream up again instead of ending it.",
        lines,
    )

print("Setup abort retry passed: an ABORT before START retries once (with a media reset after OPEN), a second one ends setup, and one after START ends the stream.")
