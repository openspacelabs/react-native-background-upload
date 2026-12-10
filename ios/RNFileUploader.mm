#import "RNFileUploader.h"

#if __has_include("react_native_background_upload-Swift.h")
#import "react_native_background_upload-Swift.h"
#else
#import <react_native_background_upload/react_native_background_upload-Swift.h>
#endif

#include <exception>

@interface RNFileUploader () <RNFileUploaderEventDelegate>
@end

@implementation RNFileUploader

- (instancetype)init
{
  self = [super init];
  if (self) {
    [RNBackgroundUpload setEventDelegate:self];
  }
  return self;
}

- (void)invalidate
{
  [RNBackgroundUpload clearEventDelegate:self];
}

+ (BOOL)requiresMainQueueSetup
{
  return NO;
}

- (dispatch_queue_t)methodQueue
{
  static dispatch_queue_t queue;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    queue = dispatch_queue_create("ai.openspace.rnbgupload.module", DISPATCH_QUEUE_SERIAL);
  });

  return queue;
}

+ (NSString *)moduleName
{
  return @"RNFileUploader";
}

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params
{
  return std::make_shared<facebook::react::NativeRNFileUploaderSpecJSI>(params);
}

#pragma mark - Exported methods

- (void)configure:(NSDictionary *)options
{
  [RNBackgroundUpload.shared configure:options];
}

- (void)enqueue:(NSDictionary *)entry
        resolve:(RCTPromiseResolveBlock)resolve
         reject:(RCTPromiseRejectBlock)reject
{
  [RNBackgroundUpload.shared enqueue:entry resolve:resolve reject:reject];
}

- (void)pause:(NSDictionary *)scope
      resolve:(RCTPromiseResolveBlock)resolve
       reject:(RCTPromiseRejectBlock)reject
{
  [RNBackgroundUpload.shared pause:scope resolve:resolve reject:reject];
}

- (void)resume:(NSDictionary *)scope
       resolve:(RCTPromiseResolveBlock)resolve
        reject:(RCTPromiseRejectBlock)reject
{
  [RNBackgroundUpload.shared resume:scope resolve:resolve reject:reject];
}

- (void)cancel:(NSString *)id
       resolve:(RCTPromiseResolveBlock)resolve
        reject:(RCTPromiseRejectBlock)reject
{
  [RNBackgroundUpload.shared cancel:id resolve:resolve reject:reject];
}

- (void)setWifiOnly:(BOOL)enabled
            resolve:(RCTPromiseResolveBlock)resolve
             reject:(RCTPromiseRejectBlock)reject
{
  [RNBackgroundUpload.shared setWifiOnly:enabled resolve:resolve reject:reject];
}

- (void)updateHeaders:(NSDictionary *)patch
              resolve:(RCTPromiseResolveBlock)resolve
               reject:(RCTPromiseRejectBlock)reject
{
  [RNBackgroundUpload.shared updateHeaders:patch resolve:resolve reject:reject];
}

- (NSArray<NSDictionary *> *)getRequests
{
  return [RNBackgroundUpload.shared getRequests];
}

- (void)getUnacknowledgedEvents:(RCTPromiseResolveBlock)resolve
                         reject:(RCTPromiseRejectBlock)reject
{
  [RNBackgroundUpload.shared getUnacknowledgedEvents:resolve reject:reject];
}

- (void)takeDiagnostics:(RCTPromiseResolveBlock)resolve
                 reject:(RCTPromiseRejectBlock)reject
{
  [RNBackgroundUpload.shared takeDiagnostics:resolve reject:reject];
}

- (void)ackEvents:(NSArray *)ids
          resolve:(RCTPromiseResolveBlock)resolve
           reject:(RCTPromiseRejectBlock)reject
{
  [RNBackgroundUpload.shared ackEvents:ids resolve:resolve reject:reject];
}

#pragma mark - RNFileUploaderEventDelegate

- (void)safeEmit:(void (^)(RNFileUploader *emitter))block
{
  try {
    block(self);
  } catch (const std::exception &e) {
  }
}

- (void)emitState:(NSDictionary *)body
{
  [self safeEmit:^(RNFileUploader *m) { [m emitOnState:body]; }];
}

- (void)emitProgress:(NSDictionary *)body
{
  [self safeEmit:^(RNFileUploader *m) { [m emitOnProgress:body]; }];
}

- (void)emitAttempt:(NSDictionary *)body
{
  [self safeEmit:^(RNFileUploader *m) { [m emitOnAttempt:body]; }];
}

- (void)emitSettled:(NSDictionary *)body
{
  [self safeEmit:^(RNFileUploader *m) { [m emitOnSettled:body]; }];
}

@end
