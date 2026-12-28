TARGET := iphone:clang:latest:15.5
INSTALL_TARGET_PROCESSES = Soum
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SoumPerf

SoumPerf_FILES = SoumPerf.m
SoumPerf_CFLAGS = -fobjc-arc -O2 -Wall -Wextra
SoumPerf_FRAMEWORKS = Foundation UIKit CoreFoundation

include $(THEOS_MAKE_PATH)/tweak.mk
