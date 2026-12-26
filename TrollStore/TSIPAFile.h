#import <Foundation/Foundation.h>

/* One file selection, retained through confirmation and any installation retry. */
@interface TSIPAFile : NSObject
- (instancetype)initWithURL:(NSURL *)url openInPlace:(BOOL)openInPlace;
- (NSError *)readWithAccessor:(NSError *(^)(NSString *path))accessor;
@end
