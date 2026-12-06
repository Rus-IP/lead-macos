#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Self-gating compatibility fix for macOS 14+ AppKit _NSDisplayLink on
// non-Metal OCLP systems where QuartzCoreOld.dylib's CADisplayLink works
// natively at 60 Hz but AppKit's CGDirectDisplayID lookup fails and leaves
// _underlyingDisplayLink == nil.
//
// No-op on native Metal Macs (where _underlyingDisplayLink is already valid)
// and on macOS versions without matching _NSDisplayLink runtime layout.
// Set env LEADMAC_DISABLE_DISPLAYLINK_FIX=1 to disable.
void LeadMacInstallDisplayLinkFix(void (* _Nullable logFn)(NSString *message));

NS_ASSUME_NONNULL_END
