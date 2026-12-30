include $(THEOS)/makefiles/common.mk

TWEAK_NAME = PTSilentCall
PTSilentCall_FILES = Tweak.xm
PTSilentCall_CFLAGS = -Wno-deprecated-declarations -Wno-unused-function -Wno-unused-variable -Wno-objc-method-access
# 版本由顶层 Makefile 从 control 读出后 export，这里只负责转成字符串字面量
PTSilentCall_CFLAGS += -DPT_VERSION='"$(PT_VERSION)"'
PTSilentCall_FRAMEWORKS = Foundation UIKit
PTSilentCall_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
