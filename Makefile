TARGET := iphone:clang:14.5:12.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = Preferences
THEOS_PLATFORM_DEB_COMPRESSION_TYPE = gzip

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LiquidGlassSwitch
LiquidGlassSwitch_FILES = Tweak.x
LiquidGlassSwitch_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
LiquidGlassSwitch_FRAMEWORKS = UIKit QuartzCore CoreImage

include $(THEOS_MAKE_PATH)/tweak.mk
