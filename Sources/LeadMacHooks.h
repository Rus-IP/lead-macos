#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Absolute path to LeadMac log file (~/Library/Logs/LeadMac/leadmac.log).
NSString *LeadMacLogFilePath(void);

/// Writes a [LeadMacDiag:mark] N entry into the log and returns the mark number.
NSInteger LeadMacWriteBugMark(void);

/// General logging helper used by hooks and UI.
void LeadMacLog(NSString *tag, NSString *message, BOOL sync);

NS_ASSUME_NONNULL_END
