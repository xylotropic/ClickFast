// Exercises the actual experimental dispatcher with Foundation mocks, not phone input.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import "../IPhoneUseRunner/IPhoneUseRunnerUITests/IPURSemanticActivation.h"

static int calls, lastAction, failures;
static BOOL supported = YES, acknowledge = YES, throwAction, wrongHit;
static NSError *actionError;
static id activeElement;

@interface ProbeElement : NSObject
- (int)processIdentifier;
@end
@implementation ProbeElement
- (int)processIdentifier { return 42; }
@end
@interface ProbeAction : NSObject
@property int number;
- (instancetype)initWithAXAction:(int)number;
- (int)actionNumber;
@end
@implementation ProbeAction
- (instancetype)initWithAXAction:(int)number { if ((self = [super init])) _number = number; return self; }
- (int)actionNumber { return self.number; }
@end
@interface WrongNumberAction : ProbeAction @end
@implementation WrongNumberAction
- (int)actionNumber { return 999; }
@end
@interface WrongInitAction : NSObject
- (instancetype)initWithAXAction:(id)number;
- (int)actionNumber;
@end
@implementation WrongInitAction
- (instancetype)initWithAXAction:(id)number { return [super init]; }
- (int)actionNumber { return 2010; }
@end
@interface ProbeClient : NSObject
- (BOOL)isAccessibilitySupported;
- (id)accessibilityElementForElementAtPoint:(CGPoint)point error:(NSError **)error;
- (BOOL)performAction:(id)action onElement:(id)element value:(id)value error:(NSError **)error;
@end
@implementation ProbeClient
- (BOOL)isAccessibilitySupported { return supported; }
- (id)accessibilityElementForElementAtPoint:(CGPoint)point error:(NSError **)error {
  return wrongHit ? [ProbeElement new] : activeElement;
}
- (BOOL)performAction:(id)action onElement:(id)element value:(id)value error:(NSError **)error {
  calls++; lastAction = [action actionNumber];
  if (throwAction) @throw [NSException exceptionWithName:@"ProbeException" reason:@"lost reply" userInfo:nil];
  if (actionError) *error = actionError;
  return acknowledge;
}
@end
@interface WrongClient : NSObject
- (BOOL)isAccessibilitySupported;
- (BOOL)performAction:(int)action onElement:(id)element value:(id)value error:(NSError **)error;
@end
@implementation WrongClient
- (BOOL)isAccessibilitySupported { return YES; }
- (BOOL)performAction:(int)action onElement:(id)element value:(id)value error:(NSError **)error { calls++; return YES; }
@end

static void check(NSString *name, Class actionClass, id client, int pid, NSString *state, int expectedCalls) {
  calls = 0; lastAction = 0;
  NSDictionary *result = IPURSemanticActivate(actionClass, client, activeElement, pid, CGPointMake(20, 30));
  BOOL ok = [result[@"state"] isEqual:state] && calls == expectedCalls &&
    [result[@"attempted"] boolValue] == (expectedCalls == 1) &&
    (expectedCalls == 0 || lastAction == 2010) && result[@"dispatch_ms"] != nil;
  printf("%s semantic activation %s (calls=%d)\n", ok ? "PASS" : "FAIL", name.UTF8String, calls);
  if (!ok) { failures++; NSLog(@"%@", result); }
}
int main(void) { @autoreleasepool {
  activeElement = [ProbeElement new]; id client = [ProbeClient new];
  check(@"acknowledgement is not verified completion", ProbeAction.class, client, 42, @"acknowledged", 1);
  acknowledge = NO; check(@"false receipt stays unknown", ProbeAction.class, client, 42, @"unknown", 1); acknowledge = YES;
  actionError = [NSError errorWithDomain:@"Probe" code:7 userInfo:nil];
  check(@"error stays unknown", ProbeAction.class, client, 42, @"unknown", 1); actionError = nil;
  throwAction = YES; check(@"exception stays unknown", ProbeAction.class, client, 42, @"unknown", 1); throwAction = NO;
  check(@"missing class refuses before dispatch", Nil, client, 42, @"not_sent", 0);
  check(@"wrong initializer ABI refuses", WrongInitAction.class, client, 42, @"not_sent", 0);
  check(@"wrong action number refuses", WrongNumberAction.class, client, 42, @"not_sent", 0);
  check(@"integer client ABI refuses", ProbeAction.class, [WrongClient new], 42, @"not_sent", 0);
  supported = NO; check(@"unsupported AX refuses", ProbeAction.class, client, 42, @"not_sent", 0); supported = YES;
  check(@"different process refuses", ProbeAction.class, client, 99, @"not_sent", 0);
  wrongHit = YES; check(@"covered target refuses", ProbeAction.class, client, 42, @"not_sent", 0); wrongHit = NO;
  return failures ? 1 : 0;
} }
