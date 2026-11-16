// Development-only semantic activation candidate. See docs/semantic-input-research.md.
// Foundation-only so the same dispatcher can be fault-injected on the Mac.
#pragma once
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/message.h>
#include <string.h>
#include <math.h>

@protocol IPURSemanticActionContract
- (instancetype)initWithAXAction:(int)number;
- (int)actionNumber;
@end
@protocol IPURSemanticClientContract
- (BOOL)isAccessibilitySupported;
- (id)accessibilityElementForElementAtPoint:(CGPoint)point error:(NSError **)error;
- (BOOL)performAction:(id)action onElement:(id)element value:(id)value error:(NSError **)error;
@end
@protocol IPURSemanticElementContract
- (int)processIdentifier;
@end

static inline const char *IPURSemanticType(const char *type) {
  while (*type && strchr("rnNoORV", *type)) type++;
  return type;
}
static inline BOOL IPURSemanticSignature(NSMethodSignature *signature, const char *result,
                                        const char *const *arguments, NSUInteger count) {
  if (!signature || signature.numberOfArguments != count + 2 ||
      strcmp(IPURSemanticType(signature.methodReturnType), result)) return NO;
  for (NSUInteger i = 0; i < count; i++) {
    if (strcmp(IPURSemanticType([signature getArgumentTypeAtIndex:i + 2]), arguments[i])) return NO;
  }
  return YES;
}

// 2010 is established in Apple's matching simulator AXRuntime; device support is unproven.
// A service acknowledgement is deliberately distinct from verified UI completion.
static inline NSDictionary *IPURSemanticActivate(Class actionClass, id client, id element,
                                                 int pid, CGPoint point) {
  NSMutableDictionary *result = [@{@"state": @"not_sent", @"attempted": @NO,
    @"dispatch_ms": @0, @"action_number": @2010} mutableCopy];
  BOOL attempted = NO;
  double dispatchStart = 0;
  @try {
    const char *initArgs[] = {@encode(int)};
    const char *performArgs[] = {@encode(id), @encode(id), @encode(id), @encode(NSError *__autoreleasing *)};
    const char *hitArgs[] = {@encode(CGPoint), @encode(NSError *__autoreleasing *)};
    if (!actionClass || !client || !element || pid <= 0 || !isfinite(point.x) || !isfinite(point.y) ||
        !IPURSemanticSignature([actionClass instanceMethodSignatureForSelector:@selector(initWithAXAction:)], @encode(id), initArgs, 1) ||
        !IPURSemanticSignature([actionClass instanceMethodSignatureForSelector:@selector(actionNumber)], @encode(int), NULL, 0) ||
        !IPURSemanticSignature([client methodSignatureForSelector:@selector(performAction:onElement:value:error:)], @encode(BOOL), performArgs, 4) ||
        !IPURSemanticSignature([client methodSignatureForSelector:@selector(isAccessibilitySupported)], @encode(BOOL), NULL, 0) ||
        !IPURSemanticSignature([client methodSignatureForSelector:@selector(accessibilityElementForElementAtPoint:error:)], @encode(id), hitArgs, 2) ||
        !IPURSemanticSignature([element methodSignatureForSelector:@selector(processIdentifier)], @encode(int), NULL, 0)) {
      result[@"diagnostic"] = @"Required semantic action ABI is unavailable"; return result;
    }
    if (![(id<IPURSemanticClientContract>)client isAccessibilitySupported] ||
        [(id<IPURSemanticElementContract>)element processIdentifier] != pid) {
      result[@"diagnostic"] = @"Accessibility channel or target process changed"; return result;
    }
    NSError *hitError = nil;
    id hit = [(id<IPURSemanticClientContract>)client accessibilityElementForElementAtPoint:point error:&hitError];
    if (!hit || hitError || ![hit isEqual:element]) {
      result[@"diagnostic"] = @"Target does not own the current hit-tested point"; return result;
    }
    id<IPURSemanticActionContract> action = [(id<IPURSemanticActionContract>)[actionClass alloc] initWithAXAction:2010];
    if (!action || [action actionNumber] != 2010) {
      result[@"diagnostic"] = @"Activation object did not preserve its action number"; return result;
    }
    NSError *error = nil;
    attempted = YES; result[@"attempted"] = @YES;
    dispatchStart = NSProcessInfo.processInfo.systemUptime;
    BOOL acknowledged = [(id<IPURSemanticClientContract>)client performAction:action onElement:element value:nil error:&error];
    result[@"dispatch_ms"] = @((NSProcessInfo.processInfo.systemUptime - dispatchStart) * 1000);
    result[@"state"] = acknowledged && !error ? @"acknowledged" : @"unknown";
    if (error) { result[@"error_domain"] = error.domain; result[@"error_code"] = @(error.code); }
  } @catch (NSException *exception) {
    result[@"state"] = attempted ? @"unknown" : @"not_sent";
    result[@"exception"] = exception.name;
    if (attempted) result[@"dispatch_ms"] = @((NSProcessInfo.processInfo.systemUptime - dispatchStart) * 1000);
  }
  return result;
}
