#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN



@interface PythonBridge : NSObject


+ (BOOL)startWithResourcePath:(NSString *)resourcePath error:(NSError **)error;



+ (nullable NSString *)callModule:(NSString *)module
                         function:(NSString *)function
                         argument:(NSString *)argument;

@end

NS_ASSUME_NONNULL_END
