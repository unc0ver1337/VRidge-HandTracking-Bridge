#import "Tracker.h"
#import "../Network/Wire.h"
#import <AVFoundation/AVFoundation.h>
#import "CoreMLTracker.h"
#import <CoreImage/CoreImage.h>
#import <simd/simd.h>
#include <map>
#include <atomic>

@interface VHTracker () <AVCaptureVideoDataOutputSampleBufferDelegate>
@end
@implementation VHTracker {
    AVCaptureSession *_session; AVCaptureDevice *_camera;
    dispatch_queue_t _captureQueue; dispatch_queue_t _inferenceQueue;
    VHCoreMLTracker *_request; CIContext *_context;
    struct Track {corehands::Point wrist;double capture;int side;};
    std::map<uint32_t,Track> _tracks;uint32_t _nextTrack;
    NSDictionary *_settings; std::atomic_bool _busy; std::atomic_bool _wanted;
    uint32_t _sequence;
    CVPixelBufferPoolRef _pool; int _width,_height;
    NSHashTable<AVCaptureSession *> *_hostSessions;
    NSHashTable<AVCaptureSession *> *_ownedSessions;
}
- (instancetype)initWithSettings:(NSDictionary *)settings {
    if((self=[super init])){
        _settings=settings; _captureQueue=dispatch_queue_create("vh.capture",DISPATCH_QUEUE_SERIAL); _inferenceQueue=dispatch_queue_create("vh.mediapipe",DISPATCH_QUEUE_SERIAL);

        _nextTrack = 1;
        _busy = false;
        _wanted = false;
        _pool = nullptr;
        _width = 640;
        _height = 480;
        dispatch_async(_inferenceQueue, ^{
            NSError *error = nil;
            self->_request = [[VHCoreMLTracker alloc] initWithBundle:NSBundle.mainBundle error:&error];
            if (!self->_request) NSLog(@"Core ML models unavailable: %@", error);
        });
        _context=[CIContext contextWithOptions:@{kCIContextCacheIntermediates:@NO}];
        _hostSessions=[NSHashTable weakObjectsHashTable];
        _ownedSessions=[NSHashTable weakObjectsHashTable];
        NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(interrupted:) name:AVCaptureSessionWasInterruptedNotification object:nil];
        [nc addObserver:self selector:@selector(interrupted:) name:AVCaptureSessionRuntimeErrorNotification object:nil];
        [nc addObserver:self selector:@selector(resume:) name:AVCaptureSessionInterruptionEndedNotification object:nil];
        [nc addObserver:self selector:@selector(hostStarted:) name:AVCaptureSessionDidStartRunningNotification object:nil];
        [nc addObserver:self selector:@selector(hostStopped:) name:AVCaptureSessionDidStopRunningNotification object:nil];
    } return self;
}
- (void)emit:(NSString *)text { dispatch_async(dispatch_get_main_queue(),^{if(self.status)self.status(text);}); }
- (void)start {
    _wanted=YES;
    AVAuthorizationStatus auth=[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if(auth==AVAuthorizationStatusNotDetermined){
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted){ if(granted)dispatch_async(dispatch_get_main_queue(),^{if(self->_wanted)[self start];}); else [self emit:@"Camera permission denied"]; }]; return;
    }
    if(auth!=AVAuthorizationStatusAuthorized){[self emit:@"Camera permission denied"];return;}
    dispatch_async(_captureQueue,^{if(self->_wanted)[self configure];});
}
- (void)configure {
    if(_session)return;
    for(AVCaptureSession *host in _hostSessions){
        if(host.running){[self emit:@"VRidge is using camera; hand tracking waits"];return;}
    }
    _camera=[AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInUltraWideCamera mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionBack];
    if(!_camera){[self emit:@"Ultra-wide camera unavailable"];return;}
    NSError *error=nil; AVCaptureDeviceInput *input=[AVCaptureDeviceInput deviceInputWithDevice:_camera error:&error];
    if(!input){[self emit:error.localizedDescription];return;}
    AVCaptureSession *s=[AVCaptureSession new]; [s beginConfiguration]; s.sessionPreset=AVCaptureSessionPresetInputPriority;
    if(![s canAddInput:input]){[s commitConfiguration];[self emit:@"Camera busy; VRidge preserved"];return;}
    [s addInput:input];
    AVCaptureDeviceFormat *best=nil; double score=DBL_MAX; double bestFPS=30;
    double desired=30; // Stable 30 FPS capture and MediaPipe budget.
    for(AVCaptureDeviceFormat *format in _camera.formats){
        CMVideoDimensions d=CMVideoFormatDescriptionGetDimensions(format.formatDescription);
        double maxFPS=0;bool supports30=false;
        for(AVFrameRateRange *r in format.videoSupportedFrameRateRanges){
            maxFPS=MAX(maxFPS,r.maxFrameRate);if(r.minFrameRate<=30&&r.maxFrameRate>=30)supports30=true;
        }
        if(!supports30)continue;
        double v=fabs((double)d.width-_width)+fabs((double)d.height-_height)+(maxFPS<desired?2000:0);
        if(v<score){score=v; best=format;bestFPS=MIN(desired,maxFPS);}
    }
    if(!best||![_camera lockForConfiguration:&error]){[s commitConfiguration];[self emit:error.localizedDescription?:@"No compatible capture format"];return;}
    _camera.activeFormat=best;
    if(_camera.geometricDistortionCorrectionSupported)_camera.geometricDistortionCorrectionEnabled=YES;
    _camera.activeVideoMinFrameDuration=CMTimeMake(1,(int32_t)bestFPS); _camera.activeVideoMaxFrameDuration=CMTimeMake(1,(int32_t)bestFPS);
    [_camera unlockForConfiguration];
    AVCaptureVideoDataOutput *out=[AVCaptureVideoDataOutput new]; out.alwaysDiscardsLateVideoFrames=YES;
    out.videoSettings=@{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA)};
    [out setSampleBufferDelegate:self queue:_captureQueue];
    if(![s canAddOutput:out]){[s commitConfiguration];[self emit:@"Capture output unavailable"];return;}
    [s addOutput:out]; AVCaptureConnection *connection=[out connectionWithMediaType:AVMediaTypeVideo];
    // Keep native sensor orientation regardless of interface rotation. MediaPipe image orientation and
    // packet coordinates refer to that SAME image; UI autorotation cannot move hands.
    if(@available(iOS 17.0,*)){
        if([connection isVideoRotationAngleSupported:0])connection.videoRotationAngle=0;
    }else if(connection.isVideoOrientationSupported){connection.videoOrientation=AVCaptureVideoOrientationLandscapeRight;}
    if(connection.isVideoMirroringSupported){connection.automaticallyAdjustsVideoMirroring=NO;connection.videoMirrored=NO;}
    if(connection.isCameraIntrinsicMatrixDeliverySupported)connection.cameraIntrinsicMatrixDeliveryEnabled=YES;
    [s commitConfiguration]; _session=s;[_ownedSessions addObject:s];
    NSDictionary *attributes=@{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA),(id)kCVPixelBufferWidthKey:@(_width),(id)kCVPixelBufferHeightKey:@(_height),(id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    CVPixelBufferPoolCreate(kCFAllocatorDefault,nullptr,(__bridge CFDictionaryRef)attributes,&_pool);
    [s startRunning]; if(s.running)[self emit:@"Hand tracking started"];
}
- (void)stop {
    _wanted=NO;
    dispatch_async(_captureQueue,^{
        [self teardown];
    });
}
- (void)teardown {
    // Only this tweak's own session. Existing host capture sessions are observed,
    // never stopped, swizzled, or reconfigured.
    [_session stopRunning]; _session=nil; _camera=nil;
    dispatch_sync(_inferenceQueue,^{self->_tracks.clear(); [self->_request reset];});
    if(_pool){CVPixelBufferPoolRelease(_pool);_pool=nullptr;}
}
- (void)hostStarted:(NSNotification *)n {
    AVCaptureSession *host=n.object;
    dispatch_async(_captureQueue,^{
        if([self->_ownedSessions containsObject:host])return;
        [self->_hostSessions addObject:host];
        if(self->_session){[self teardown];[self emit:@"VRidge camera takes priority; tracking paused"];}
    });
}
- (void)hostStopped:(NSNotification *)n {
    AVCaptureSession *host=n.object;
    dispatch_async(_captureQueue,^{
        if([self->_ownedSessions containsObject:host])return;
        [self->_hostSessions removeObject:host];
        if(self->_wanted&&!self->_session)[self configure];
    });
}
- (void)interrupted:(NSNotification *)n {
    dispatch_async(_captureQueue,^{
        if(n.object!=self->_session)return;
        [self emit:@"Camera interrupted; tracking suspended, VRidge preserved"];
        if([n.name isEqual:AVCaptureSessionRuntimeErrorNotification]){
            [self teardown];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC),self->_captureQueue,^{if(self->_wanted)[self configure];});
        }
        // Ordinary interruptions retain the session until interruption-end.
    });
}
- (void)resume:(NSNotification *)n {
    dispatch_async(_captureQueue,^{if(n.object==self->_session&&self->_wanted)[self->_session startRunning];});
}
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sample fromConnection:(AVCaptureConnection *)connection {
    if(!_wanted||_busy.exchange(true))return;
    CVPixelBufferRef source=CMSampleBufferGetImageBuffer(sample); size_t sw=CVPixelBufferGetWidth(source),sh=CVPixelBufferGetHeight(source);
    CVPixelBufferRef scaled=nullptr;
    const bool nativeSize=(sw==(size_t)_width&&sh==(size_t)_height);
    if(nativeSize){scaled=source;CVPixelBufferRetain(scaled);}
    else if(!_pool||CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,_pool,&scaled)!=kCVReturnSuccess){_busy=false;return;}
    // Centre-crop preserving aspect. Apply the identical affine transform to K.
    double scale=MAX((double)_width/sw,(double)_height/sh); double ox=(_width-sw*scale)/2,oy=(_height-sh*scale)/2;
    if(!nativeSize){
        CIImage *image=[CIImage imageWithCVPixelBuffer:source];
        image=[image imageByApplyingTransform:CGAffineTransformMake(scale,0,0,scale,ox,oy)];
        [_context render:image toCVPixelBuffer:scaled bounds:CGRectMake(0,0,_width,_height) colorSpace:nil];
    }
    VHHeader header={}; memcpy(header.magic,"MPBR",4);header.version=3;header.flags=2;header.sequence=_sequence++; header.width=_width;header.height=_height;
    // Convert sample time from capture session clock into host clock used by sync.
    CMTime pts=CMSampleBufferGetPresentationTimeStamp(sample);
    CMClockRef clock=_session.synchronizationClock;
    header.capture=CMTimeGetSeconds(clock?CMSyncConvertTime(pts,clock,CMClockGetHostTimeClock()):pts);
    CFTypeRef attachment=CMGetAttachment(sample,kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,nullptr);
    if(attachment&&CFGetTypeID(attachment)==CFDataGetTypeID()&&CFDataGetLength((CFDataRef)attachment)>=(CFIndex)sizeof(matrix_float3x3)){
        matrix_float3x3 k;memcpy(&k,CFDataGetBytePtr((CFDataRef)attachment),sizeof(k));
        header.fx=k.columns[0][0]*scale;header.fy=k.columns[1][1]*scale;
        header.cx=k.columns[2][0]*scale+ox; header.cy=k.columns[2][1]*scale+oy;
    }else{
        header.flags|=1;float f=(float)(sw/(2*tan((_camera.geometricDistortionCorrectionEnabled?_camera.activeFormat.geometricDistortionCorrectedVideoFieldOfView:_camera.activeFormat.videoFieldOfView)*M_PI/360)));
        header.fx=header.fy=f*scale;header.cx=_width*.5;header.cy=_height*.5;
    }
    dispatch_async(_inferenceQueue, ^{
        @autoreleasepool {
            if (!self->_wanted) {
                CVPixelBufferRelease(scaled);
                self->_busy = false;
                return;
            }

            NSError *error = nil;
            std::vector<corehands::Hand> observations;
            if (self->_request) {
                observations = [self->_request process:scaled capture:header.capture error:&error];
            }
            CVPixelBufferRelease(scaled);
            if (error) NSLog(@"Core ML frame: %@", error);

            for (auto track = self->_tracks.begin(); track != self->_tracks.end();) {
                if (header.capture - track->second.capture > .7) track = self->_tracks.erase(track);
                else ++track;
            }

            VHHand records[2] = {};
            VHHeader packet = header;
            for (const auto& observation : observations) {
                if (packet.count == 2) break;
                VHHand &hand = records[packet.count];
                hand.side = observation.side;
                hand.fingerCapture = header.capture;
                const auto &wrist = observation.landmarks[0];

                float best = .32f;
                for (const auto& track : self->_tracks) {
                    if (packet.count && track.first == records[0].identity) continue;
                    float dx = wrist.x - track.second.wrist.x;
                    float dy = wrist.y - track.second.wrist.y;
                    float cost = std::hypot(dx, dy) + (hand.side == track.second.side ? 0 : .06f);
                    if (cost < best) {
                        best = cost;
                        hand.identity = track.first;
                    }
                }
                if (!hand.identity) hand.identity = self->_nextTrack++;
                self->_tracks[hand.identity] = {wrist, header.capture, hand.side};

                for (int j = 0; j < 21; ++j) {
                    const auto &point = observation.landmarks[j];
                    const auto &world = observation.world[j];
                    hand.landmarks[j][0] = std::clamp(point.x, 0.f, 1.f);
                    hand.landmarks[j][1] = std::clamp(point.y, 0.f, 1.f);
                    // The model gates presence for the whole hand, not individual joints.
                    hand.landmarks[j][2] = 1;
                    hand.world[j][0] = world.x;
                    hand.world[j][1] = world.y;
                    hand.world[j][2] = world.z;
                }
                ++packet.count;
            }

            NSMutableData *data = [NSMutableData dataWithBytes:&packet length:sizeof(packet)];
            [data appendBytes:records length:packet.count * sizeof(VHHand)];
            if (self.frame && self->_wanted) self.frame(data);
            self->_busy = false;
        }
    });
}

- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; if(_pool)CVPixelBufferPoolRelease(_pool); }
@end
