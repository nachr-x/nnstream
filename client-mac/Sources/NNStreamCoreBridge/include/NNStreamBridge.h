#import <Foundation/Foundation.h>
#include <stdbool.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    uint16_t width;
    uint16_t height;
    uint16_t fps;
    uint16_t fecPercent;
    uint32_t bitrateKbps;
    bool hdrEnabled;
    bool useVirtualDisplay;
    bool keepVirtualDisplayOnDisconnect;
    bool localCursorEnabled;
    bool audioEnabled;
    bool muteHostAudio;
    bool gamepadEnabled;
    bool clipboardSyncEnabled;
} NNStreamConfigC;

typedef struct {
    double fps;
    double bitrateMbps;
    double rxBitrateMbps;
    double avgFrameIntervalMs;
    double p95FrameIntervalMs;
    double rttMs;
    double hostEncodeMs;
    double decodeMs;
    uint64_t fecRecoveredStripes;
    uint64_t droppedFrames;
    double packetLossPercent;
} NNStreamStatsC;

typedef struct {
    bool hasVirtualDisplayDriver;
    bool hasVigemDriver;
    bool supportsClipboardText;
    bool hasVirtualAudioDriver;
} NNServerCapabilitiesC;

typedef NS_ENUM(NSInteger, NNHostProbeStatus) {
    NNHostProbeStatusUnreachable = 0,
    NNHostProbeStatusNetworkAlivePortClosed = 1,
    NNHostProbeStatusServiceReady = 2,
};

typedef NS_ENUM(NSInteger, NNRouteInterfaceKind) {
    NNRouteInterfaceKindUnknown = 0,
    NNRouteInterfaceKindEthernet = 1,
    NNRouteInterfaceKindWiFi = 2,
    NNRouteInterfaceKindTunnel = 3,
    NNRouteInterfaceKindLoopback = 4,
};

typedef struct {
    NNHostProbeStatus status;
    NNRouteInterfaceKind routeKind;
    double rttMs; // < 0 when unavailable
    uint32_t resolvedIpv4HostOrder; // 0 when unresolved
} NNHostProbeResultC;

typedef NS_ENUM(uint8_t, NNPowerAction) {
    NNPowerActionShutdown = 1,
    NNPowerActionRestart = 2,
};

typedef void (^NNVideoFrameHandler)(uint32_t frameId,
                                    NSData *annexBData,
                                    uint64_t captureTsUs,
                                    double hostEncodeMs,
                                    BOOL isIdr,
                                    BOOL isHdr10);

typedef void (^NNCursorShapeHandler)(BOOL visible,
                                     BOOL hasBitmap,
                                     uint16_t width,
                                     uint16_t height,
                                     int16_t hotspotX,
                                     int16_t hotspotY,
                                     NSData * _Nullable bgraData);

typedef void (^NNCursorPositionHandler)(uint16_t normX, uint16_t normY);

typedef void (^NNGamepadRumbleHandler)(uint8_t controllerIndex,
                                       uint8_t largeMotor,
                                       uint8_t smallMotor);

typedef void (^NNAudioFrameHandler)(uint32_t seq,
                                    uint64_t timestampUs,
                                    NSData *pcmData,
                                    uint16_t sampleRate,
                                    uint8_t channels,
                                    uint8_t format,
                                    BOOL isRecovered);

typedef void (^NNDisplayColorInfoHandler)(uint16_t sdrWhiteNits,
                                          uint16_t maxLuminanceNits,
                                          BOOL hdrActive);

typedef void (^NNClipboardTextHandler)(NSString *text);

typedef void (^NNDisconnectHandler)(NSString *reason);
typedef void (^NNDiagnosticLogHandler)(NSString *message);

@interface NNStreamClientCore : NSObject

@property (nonatomic, copy, nullable) NNVideoFrameHandler onVideoFrame;
@property (nonatomic, copy, nullable) NNAudioFrameHandler onAudioFrame;
@property (nonatomic, copy, nullable) NNCursorShapeHandler onCursorShape;
@property (nonatomic, copy, nullable) NNCursorPositionHandler onCursorPosition;
@property (nonatomic, copy, nullable) NNGamepadRumbleHandler onGamepadRumble;
@property (nonatomic, copy, nullable) NNDisplayColorInfoHandler onDisplayColorInfo;
@property (nonatomic, copy, nullable) NNClipboardTextHandler onClipboardText;
@property (nonatomic, copy, nullable) NNDisconnectHandler onDisconnected;
@property (nonatomic, copy, nullable) NNDiagnosticLogHandler onDiagnosticLog;

@property (nonatomic, readonly) BOOL isConnected;
@property (nonatomic, readonly, copy) NSString *serverGpuName;
@property (nonatomic, readonly) NNServerCapabilitiesC serverCapabilities;

- (BOOL)connectToHost:(NSString *)host
          controlPort:(uint16_t)controlPort
            mediaPort:(uint16_t)mediaPort
               config:(NNStreamConfigC)config
                error:(NSError * _Nullable * _Nullable)outError;

- (void)updateConfig:(NNStreamConfigC)config;
- (void)requestIdr;
- (void)sendClipboardText:(NSString *)text;
- (void)disconnect;
- (void)disconnectWithForceRestoreDisplay:(BOOL)forceRestoreDisplay;
+ (BOOL)sendForceRestoreDisplayToHost:(NSString *)host
                          controlPort:(uint16_t)controlPort
                            timeoutMs:(int)timeoutMs;
+ (BOOL)sendPowerAction:(NNPowerAction)action
                 toHost:(NSString *)host
            controlPort:(uint16_t)controlPort
                  force:(BOOL)force
              timeoutMs:(int)timeoutMs
                  error:(NSError * _Nullable * _Nullable)outError;

+ (nullable NSString *)lookupArpMacForHost:(NSString *)host;
+ (BOOL)sendWakeOnLanToMac:(NSString *)macAddress
                  hostHint:(nullable NSString *)hostHint
                     error:(NSError * _Nullable * _Nullable)outError;
+ (NNHostProbeStatus)probeHost:(NSString *)host
                     mediaPort:(uint16_t)mediaPort
                     timeoutMs:(int)timeoutMs;
+ (NNHostProbeResultC)probeHostDetails:(NSString *)host
                             mediaPort:(uint16_t)mediaPort
                             timeoutMs:(int)timeoutMs;
+ (NNRouteInterfaceKind)routeKindForHost:(NSString *)host;

// High-priority UDP input senders (non-blocking)
- (void)sendMouseAbsX:(uint16_t)normX y:(uint16_t)normY;
- (void)sendMouseRelDx:(int16_t)dx dy:(int16_t)dy;
- (void)sendMouseButton:(uint8_t)button pressed:(BOOL)pressed;
- (void)sendMouseWheelDx:(int16_t)dx dy:(int16_t)dy;
- (void)sendKeyScancode:(uint16_t)scancode vkCode:(uint16_t)vkCode pressed:(BOOL)pressed extended:(BOOL)extended;
- (void)sendGamepadIndex:(uint8_t)index
                 buttons:(uint16_t)buttons
             leftTrigger:(uint8_t)lt
            rightTrigger:(uint8_t)rt
                 thumbLX:(int16_t)lx
                 thumbLY:(int16_t)ly
                 thumbRX:(int16_t)rx
                 thumbRY:(int16_t)ry;

- (void)recordDecodedFrameBytes:(NSUInteger)bytes decodeMs:(double)decodeMs hostEncodeMs:(double)hostEncodeMs;
- (NNStreamStatsC)statsSnapshot;

@end

NS_ASSUME_NONNULL_END
