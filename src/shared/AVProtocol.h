#pragma once
#import "AVConstants.h"
#define AIRVOICE_IPC_CMD_PLIST    APP_TMP_DIR "/ipc_cmd.plist"
#define AIRVOICE_IPC_CMD_TMP      APP_TMP_DIR "/ipc_cmd.plist.tmp"
#define AIRVOICE_IPC_REPLY_PLIST  APP_TMP_DIR "/ipc_reply.plist"

#import <Foundation/Foundation.h>
int ConnectLoopback(int timeoutMs, int *outErrno);
BOOL SendLoopbackPost(const char *path, int timeoutMs, BOOL allowFallback, NSString **outText);
BOOL SendLoopbackPostEx(const char *path, int timeoutMs, BOOL allowFallback, NSString **outText, NSString **outRawText);
