#import "AVService.h"
#import "AVProtocol.h"
#import "AVIPC.h"

int AVRunService(void) {
    [[NSFileManager defaultManager] createDirectoryAtPath:@APP_RUNTIME_DIR
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    [[NSFileManager defaultManager] createDirectoryAtPath:@APP_TMP_DIR
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    [[NSString stringWithFormat:@"%d\n", getpid()] writeToFile:@APP_PID_FILE
                                                    atomically:YES
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];

    dispatch_queue_t serialQueue = dispatch_queue_create(APP_QUEUE_LABEL, DISPATCH_QUEUE_SERIAL);
    AVDictationSession *session = [[AVDictationSession alloc] initWithQueue:serialQueue];
    if (!StartControl(session, serialQueue)) {
        AppAppendLog(@APP_LOG_FILE, @"daemon", @"Cannot open shared HTTP port");
        return 1;
    }
    // Both icon paths persist the state before posting. Plain notify_post
    // does not set the notify token's value, so always read the file.
    void (^refresh)(int) = ^(int token) {
        NSString *raw = [NSString stringWithContentsOfFile:@APP_STATE_FILE
            encoding:NSUTF8StringEncoding error:NULL];
        BOOL enabled = raw.integerValue == 1;
        [session setEnabled:enabled];
        AppNotifyWriteAndPost(APP_NOTIFY_STATE, enabled);
    };
    int toggle, start, stop, ipc;
    notify_register_dispatch(APP_NOTIFY_TOGGLE, &toggle, serialQueue, refresh);
    notify_register_dispatch(APP_NOTIFY_START, &start, serialQueue, refresh);
    notify_register_dispatch(APP_NOTIFY_STOP, &stop, serialQueue, refresh);
    notify_register_dispatch(AIRVOICE_NOTIFY_IPC_CMD, &ipc, serialQueue, ^(int token) {
        NSDictionary *request = AppReadAtomicPlist(@AIRVOICE_IPC_CMD_PLIST);
        unlink(AIRVOICE_IPC_CMD_PLIST);
        NSNumber *seq = request[@"seq"];
        if (![seq isKindOfClass:NSNumber.class] || ![request[@"cmd"] isKindOfClass:NSString.class]) return;
        [session command:request[@"cmd"] reply:^(NSDictionary *result) {
            NSMutableDictionary *reply = [result mutableCopy];
            reply[@"seq"] = seq;
            AppWriteAtomicPlist(@AIRVOICE_IPC_REPLY_PLIST, reply);
        }];
    });
    dispatch_async(serialQueue, ^{ refresh(0); });
    dispatch_main();
}
