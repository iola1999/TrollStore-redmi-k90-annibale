#import <Foundation/Foundation.h>

@interface TSInstallationController : NSObject

+ (void)openIPAAtURL:(NSURL *)url openInPlace:(BOOL)openInPlace;
+ (void)handleAppInstallFromRemoteURL:(NSURL*)remoteURL completion:(void (^)(BOOL, NSError*))completion;

+ (void)installLdid;

@end