#define main CaptureMain
#include "SystemAudioTapProbe.m"
#undef main
#include <dispatch/dispatch.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        setbuf(stdout, NULL);
        sigset_t processSignals;
        pthread_sigmask(SIG_SETMASK, NULL, &processSignals);
        printf("PROCESS_SIGNALS blockedINT=%d blockedTERM=%d\n",
               sigismember(&processSignals, SIGINT), sigismember(&processSignals, SIGTERM));
        CFRunLoopRef mainLoop = CFRunLoopGetCurrent();
        CFRunLoopSourceContext context = {0};
        CFRunLoopSourceRef source = CFRunLoopSourceCreate(NULL, 0, &context);
        CFRunLoopAddSource(mainLoop, source, kCFRunLoopDefaultMode);
        __block int status = 1;
        dispatch_async(dispatch_get_main_queue(), ^{
            printf("MAIN_RUNLOOP_READY\n");
        });
        // A dedicated thread, because dispatch workers cannot run with real-time priority.
        NSThread *captureThread = [[NSThread alloc] initWithBlock:^{
            int result = CaptureMain(argc, argv);
            dispatch_async(dispatch_get_main_queue(), ^{
                status = result;
                CFRunLoopStop(mainLoop);
            });
        }];
        captureThread.qualityOfService = NSQualityOfServiceUserInitiated;
        [captureThread start];
        printf("MAIN_RUNLOOP_BEGIN captureThread=worker\n");
        CFRunLoopRun();
        CFRunLoopRemoveSource(mainLoop, source, kCFRunLoopDefaultMode);
        CFRelease(source);
        printf("MAIN_RUNLOOP_END status=%d\n", status);
        return status;
    }
}
