# AUTO-GENERATED from app.manifest.json by scripts/sync-manifest.ts.
# IMPORTANT: LaunchDaemon MUST NOT link UIKit.
TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TOOL_NAME = airvoice7d
airvoice7d_FILES = main.m AVService.m AWWebServer.m AWResourceLoader.m AWURLRouter.m AWHTMLRewriter.m AVSound.m AVControlServer.m AVDictationSession.m AVSpeechRecognizer.m AVAssistant.m AVTextProcessor.m AVConfig.m
airvoice7d_FRAMEWORKS = Foundation AudioToolbox AVFoundation Security
airvoice7d_CFLAGS = -fobjc-arc -fobjc-exceptions -fno-threadsafe-statics -I. -I../shared -I../tls -I../audio -I$(THEOS)/sdks/iPhoneOS11.4.sdk/usr/include/libxml2 -Wno-expansion-to-defined -Wno-deprecated-declarations
airvoice7d_LDFLAGS = -Wl,-dead_strip -Wl,-no_encryption -L../audio/build -L../tls/build -lxml2 -lz -lairvoice_audio -lairvoice_tls -lmbedtls -lmbedx509 -lmbedcrypto
airvoice7d_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/tool.mk
