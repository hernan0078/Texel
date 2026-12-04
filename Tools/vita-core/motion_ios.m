// SPDX-License-Identifier: GPL-3.0-or-later
#import <CoreMotion/CoreMotion.h>
#import <UIKit/UIKit.h>
#import <simd/simd.h>
#include "guest_motion.h"

@interface TexelVitaMotion : NSObject
@property(nonatomic, strong) CMMotionManager *manager;
@property(atomic) UIInterfaceOrientation screenOrientation;
@property(nonatomic) NSTimeInterval nextOrientationUpdate;
@end
@implementation TexelVitaMotion
@end

static void update_orientation(TexelVitaMotion *device)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
            UIWindowScene *window = (UIWindowScene *)scene;
            if (@available(iOS 26.0, *)) device.screenOrientation = window.effectiveGeometry.interfaceOrientation;
            else device.screenOrientation = window.interfaceOrientation;
            break;
        }
    });
}

void *vita_motion_device_open(void)
{
    TexelVitaMotion *device = [TexelVitaMotion new];
    device.manager = [CMMotionManager new];
    if (!device.manager.deviceMotionAvailable) return NULL;
    device.manager.deviceMotionUpdateInterval = 1.0 / 60.0;
    [device.manager startDeviceMotionUpdatesUsingReferenceFrame:CMAttitudeReferenceFrameXArbitraryZVertical];
    update_orientation(device);
    return (__bridge_retained void *)device;
}

void vita_motion_device_close(void *opaque)
{
    TexelVitaMotion *device = (__bridge_transfer TexelVitaMotion *)opaque;
    [device.manager stopDeviceMotionUpdates];
}

void vita_motion_device_sample(void *opaque, struct vita_motion_state *state)
{
    TexelVitaMotion *device = (__bridge TexelVitaMotion *)opaque;
    CMDeviceMotion *sample = device.manager.deviceMotion;
    if (!sample) return;
    if (sample.timestamp >= device.nextOrientationUpdate) {
        device.nextOrientationUpdate = sample.timestamp + 0.5;
        update_orientation(device);
    }
    double angle = 0;
    switch (device.screenOrientation) {
    case UIInterfaceOrientationLandscapeRight: angle = M_PI_2; break;
    case UIInterfaceOrientationLandscapeLeft: angle = -M_PI_2; break;
    case UIInterfaceOrientationPortraitUpsideDown: angle = M_PI; break;
    default: break;
    }
    simd_quatd basis = simd_quaternion(angle, (simd_double3){0, 0, 1});
    CMAcceleration g = sample.gravity, user = sample.userAcceleration;
    CMRotationRate rate = sample.rotationRate;
    simd_double3 gravity = simd_act(basis, (simd_double3){g.x, g.y, g.z});
    simd_double3 acceleration = gravity + simd_act(basis, (simd_double3){user.x, user.y, user.z});
    simd_double3 angular = simd_act(basis, (simd_double3){rate.x, rate.y, rate.z});
    CMQuaternion attitude = sample.attitude.quaternion;
    simd_quatd q = simd_mul(simd_mul(basis, simd_quaternion((simd_double4){attitude.x, attitude.y, attitude.z, attitude.w})), simd_inverse(basis));
    simd_double4x4 matrix = simd_matrix4x4(q);
    int axis = 0;
    for (int i = 0; i < 3; ++i) {
        state->acceleration[i] = (float)acceleration[i];
        state->angular_velocity[i] = (float)angular[i];
        state->orientation[i] = 0;
        if (fabs(gravity[i]) > fabs(gravity[axis])) axis = i;
    }
    state->orientation[axis] = gravity[axis] <= 0 ? 1 : -1;
    for (int i = 0; i < 4; ++i) {
        state->quaternion[i] = (float)q.vector[i];
        for (int j = 0; j < 4; ++j) state->rotation[4*i+j] = state->north_east_down[4*i+j] = (float)matrix.columns[i][j];
    }
    state->host_timestamp = (uint64_t)(sample.timestamp * 1000000);
    state->timestamp = (uint32_t)state->host_timestamp;
}
