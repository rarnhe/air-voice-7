THEOS ?= $(HOME)/theos
SDK ?= $(THEOS)/sdks/iPhoneOS11.4.sdk
UNAME_S := $(shell uname -s)

ifeq ($(UNAME_S),Darwin)
CC := xcrun --sdk iphoneos clang
AR := xcrun --sdk iphoneos ar
RANLIB := xcrun --sdk iphoneos ranlib
NM := xcrun --sdk iphoneos nm
LDID ?= ldid
IOS_FLAGS := -arch arm64 -miphoneos-version-min=7.0 -isysroot $(SDK)
IOS_LDFLAGS :=
else
TOOLCHAIN_BIN ?= $(THEOS)/toolchain/linux/iphone/bin
CC := $(TOOLCHAIN_BIN)/clang
AR := $(TOOLCHAIN_BIN)/ar
RANLIB := $(TOOLCHAIN_BIN)/ranlib
NM := $(TOOLCHAIN_BIN)/nm
LDID ?= $(shell command -v ldid 2>/dev/null || echo $(TOOLCHAIN_BIN)/ldid)
IOS_FLAGS := -target arm64-apple-ios7.0 -isysroot $(SDK)
IOS_LDFLAGS := -fuse-ld=$(TOOLCHAIN_BIN)/ld
endif

MBEDTLS_VER := 3.6.8
MBEDTLS_DIR := $(CURDIR)/vendor/mbedtls-$(MBEDTLS_VER)
MBEDTLS_LIB_DIR := $(MBEDTLS_DIR)/library
MBEDTLS_TAR_NAME := mbedtls-$(MBEDTLS_VER).tar.bz2
LOCAL_CACHE_DIR := $(abspath $(CURDIR)/../../.theos-cache)

BUILD_DIR := $(CURDIR)/build
CONFIG_HEADER := $(CURDIR)/../vendor/mbedtls/AirVoiceTlsConfig.h
USER_CFG_MACRO := $(BUILD_DIR)/UserConfigMacro.h

OPT_FLAGS := -Os -ffunction-sections -fdata-sections
MBEDTLS_CFLAGS := $(IOS_FLAGS) $(OPT_FLAGS) -I$(CURDIR) -include $(USER_CFG_MACRO) -Wno-unused-function -Wno-macro-redefined
OBJC_CFLAGS := $(IOS_FLAGS) $(OPT_FLAGS) -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics \
	-I$(CURDIR) -I$(CURDIR)/../shared -I$(MBEDTLS_DIR)/include \
	-include $(USER_CFG_MACRO) \
	-Wall -Wextra -Wno-expansion-to-defined -Wno-deprecated-declarations

STATIC_LIBS := \
	$(BUILD_DIR)/libmbedcrypto.a \
	$(BUILD_DIR)/libmbedx509.a \
	$(BUILD_DIR)/libmbedtls.a \
	$(BUILD_DIR)/libairvoice_tls.a

.PHONY: all internal-all clean internal-clean distclean smoke verify \
	internal-stage internal-after-install internal-after-uninstall before-all after-all

all: $(STATIC_LIBS) verify

internal-all: all

internal-stage internal-after-install internal-after-uninstall before-all after-all:
	@true

$(BUILD_DIR):
	@mkdir -p $(BUILD_DIR)

$(USER_CFG_MACRO): $(CONFIG_HEADER) | $(BUILD_DIR)
	@printf '#ifndef MBEDTLS_USER_CONFIG_FILE\n#define MBEDTLS_USER_CONFIG_FILE "%s"\n#endif\n' "$(CONFIG_HEADER)" > "$@"

$(MBEDTLS_LIB_DIR)/Makefile:
	@mkdir -p $(CURDIR)/vendor
	@if [ -n "$(AIRVOICE_CACHE_DIR)" ] && [ -f "$(AIRVOICE_CACHE_DIR)/$(MBEDTLS_TAR_NAME)" ]; then \
		echo "[tls] Extracting cached $(AIRVOICE_CACHE_DIR)/$(MBEDTLS_TAR_NAME)..."; \
		tar -xjf "$(AIRVOICE_CACHE_DIR)/$(MBEDTLS_TAR_NAME)" -C "$(CURDIR)/vendor"; \
	elif [ -f "$(LOCAL_CACHE_DIR)/$(MBEDTLS_TAR_NAME)" ]; then \
		echo "[tls] Extracting local cache $(LOCAL_CACHE_DIR)/$(MBEDTLS_TAR_NAME)..."; \
		tar -xjf "$(LOCAL_CACHE_DIR)/$(MBEDTLS_TAR_NAME)" -C "$(CURDIR)/vendor"; \
	else \
		echo "[tls] Downloading $(MBEDTLS_TAR_NAME)..."; \
		curl -fsSL "https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-$(MBEDTLS_VER)/$(MBEDTLS_TAR_NAME)" -o "$(CURDIR)/vendor/$(MBEDTLS_TAR_NAME)"; \
		tar -xjf "$(CURDIR)/vendor/$(MBEDTLS_TAR_NAME)" -C "$(CURDIR)/vendor"; \
	fi

$(BUILD_DIR)/AirVoiceTlsPlatform.o: $(CURDIR)/AirVoiceTlsPlatform.c $(CONFIG_HEADER) $(USER_CFG_MACRO) $(MBEDTLS_LIB_DIR)/Makefile | $(BUILD_DIR)
	@echo "[tls] Compiling AirVoiceTlsPlatform.c (arm64 iOS 7)..."
	@$(CC) $(MBEDTLS_CFLAGS) -I$(MBEDTLS_DIR)/include -c "$(CURDIR)/AirVoiceTlsPlatform.c" -o "$@"

$(BUILD_DIR)/.mbedtls.stamp: $(MBEDTLS_LIB_DIR)/Makefile $(CONFIG_HEADER) $(USER_CFG_MACRO) $(BUILD_DIR)/AirVoiceTlsPlatform.o | $(BUILD_DIR)
	@echo "[tls] Building mbedTLS $(MBEDTLS_VER) static libraries (arm64 iOS 7)..."
	@touch "$(MBEDTLS_LIB_DIR)/error.c" \
		"$(MBEDTLS_LIB_DIR)/version_features.c" \
		"$(MBEDTLS_LIB_DIR)/ssl_debug_helpers_generated.c" \
		"$(MBEDTLS_LIB_DIR)/psa_crypto_driver_wrappers.h" \
		"$(MBEDTLS_LIB_DIR)/psa_crypto_driver_wrappers_no_static.c"
	@$(MAKE) -C "$(MBEDTLS_LIB_DIR)" -j$$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4) static \
		CC="$(CC)" \
		AR="$(AR)" \
		AR_DASH="" \
		CFLAGS="$(MBEDTLS_CFLAGS)" \
		WARNING_CFLAGS="-Wall -Wextra" \
		APPLE_BUILD=0
	@cp -f "$(MBEDTLS_LIB_DIR)/libmbedcrypto.a" "$(BUILD_DIR)/libmbedcrypto.a"
	@$(AR) rcs "$(BUILD_DIR)/libmbedcrypto.a" "$(BUILD_DIR)/AirVoiceTlsPlatform.o"
	@cp -f "$(MBEDTLS_LIB_DIR)/libmbedx509.a" "$(BUILD_DIR)/libmbedx509.a"
	@cp -f "$(MBEDTLS_LIB_DIR)/libmbedtls.a" "$(BUILD_DIR)/libmbedtls.a"
	@$(RANLIB) "$(BUILD_DIR)/libmbedcrypto.a" "$(BUILD_DIR)/libmbedx509.a" "$(BUILD_DIR)/libmbedtls.a"
	@touch "$@"

$(BUILD_DIR)/libmbedcrypto.a $(BUILD_DIR)/libmbedx509.a $(BUILD_DIR)/libmbedtls.a: $(BUILD_DIR)/.mbedtls.stamp
	@test -f "$@"

$(BUILD_DIR)/AVHTTPClient.o: $(CURDIR)/AVHTTPClient.m $(CURDIR)/AVHTTPClient.h $(CONFIG_HEADER) $(USER_CFG_MACRO) $(MBEDTLS_LIB_DIR)/Makefile | $(BUILD_DIR)
	@echo "[tls] Compiling AVHTTPClient.m (arm64 iOS 7)..."
	@$(CC) $(OBJC_CFLAGS) -c "$(CURDIR)/AVHTTPClient.m" -o "$@"

$(BUILD_DIR)/libairvoice_tls.a: $(BUILD_DIR)/AVHTTPClient.o | $(BUILD_DIR)
	@echo "[tls] Archiving libairvoice_tls.a..."
	@rm -f "$@"
	@$(AR) rcs "$@" "$<"
	@$(RANLIB) "$@"

verify: $(STATIC_LIBS)
	@if "$(NM)" -u $(STATIC_LIBS) | grep -E "(_getentropy|_getrandom|_clock_gettime)\b"; then \
		echo "[tls] ERROR: Forbidden iOS >7 symbol referenced in static libraries!" >&2; \
		exit 1; \
	fi
	@echo "[tls] Verified static libraries (zero _getentropy/_getrandom/_clock_gettime symbols)."

$(BUILD_DIR)/AirVoiceTlsSmoke.o: $(CURDIR)/AirVoiceTlsSmoke.m $(CURDIR)/AVHTTPClient.h | $(BUILD_DIR)
	@$(CC) $(OBJC_CFLAGS) -c "$(CURDIR)/AirVoiceTlsSmoke.m" -o "$@"

smoke: $(STATIC_LIBS) $(BUILD_DIR)/AirVoiceTlsSmoke.o | $(BUILD_DIR)
	@echo "[tls] Linking AirVoiceTlsSmoke (arm64 iOS 7)..."
	@$(CC) $(IOS_FLAGS) $(IOS_LDFLAGS) "$(BUILD_DIR)/AirVoiceTlsSmoke.o" \
		-L$(BUILD_DIR) -lairvoice_tls -lmbedtls -lmbedx509 -lmbedcrypto \
		-lobjc -framework Foundation -framework CoreFoundation -Wl,-dead_strip \
		-o "$(BUILD_DIR)/AirVoiceTlsSmoke"
	@if [ -x "$(LDID)" ] || command -v ldid >/dev/null 2>&1; then \
		"$(LDID)" -S "$(BUILD_DIR)/AirVoiceTlsSmoke"; \
	fi

clean:
	@rm -rf "$(BUILD_DIR)"
	@if [ -d "$(MBEDTLS_LIB_DIR)" ]; then \
		$(MAKE) -C "$(MBEDTLS_LIB_DIR)" clean >/dev/null 2>&1 || true; \
	fi

internal-clean: clean

distclean: clean
	@rm -rf "$(CURDIR)/vendor"
