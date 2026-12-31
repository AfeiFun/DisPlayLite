#ifndef CBRIDGE_H
#define CBRIDGE_H

#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>

CF_ASSUME_NONNULL_BEGIN

// MARK: 音量增益（实时线程）

/// 增益状态。界面线程写目标增益，音频实时线程读取，全程无锁。
typedef struct DLGain DLGain;

DLGain *dl_gain_create(void);
void dl_gain_destroy(DLGain *gain);
void dl_gain_set(DLGain *gain, float target);
/// IOProc 被调用的累计次数，用来判断音频是否还在流动。
uint64_t dl_gain_callbacks(DLGain *gain);
/// 取出并清零区间峰值，仅调试用。
void dl_gain_take_peaks(DLGain *gain, float *peakIn, float *peakOut);

/// 把 tap 的输入乘上增益写到输出。clientData 传 DLGain。
OSStatus dl_gain_ioproc(AudioObjectID device,
                        const AudioTimeStamp *now,
                        const AudioBufferList *input,
                        const AudioTimeStamp *inputTime,
                        AudioBufferList *output,
                        const AudioTimeStamp *outputTime,
                        void *_Nullable clientData);

// MARK: DDC/CI（仅 Apple 芯片）

/// 系统记录的显示器信息，含名称、是否虚拟显示器等；取不到返回 NULL。
CFDictionaryRef _Nullable dl_display_info(CGDirectDisplayID display) CF_RETURNS_RETAINED;

/// 找到显示器对应的 I2C 通道；没有则返回 NULL。
CFTypeRef _Nullable dl_ddc_open(CGDirectDisplayID display) CF_RETURNS_RETAINED;
typedef enum {
    DLDDCNoReply,     // 没有回应，可能还没就绪，值得重试
    DLDDCOK,
    DLDDCUnsupported, // 显示器明确表示不支持
} DLDDCResult;

/// 读取 VCP 功能。
DLDDCResult dl_ddc_read(CFTypeRef service, uint8_t code, uint16_t *current, uint16_t *max);
bool dl_ddc_write(CFTypeRef service, uint8_t code, uint16_t value);

// MARK: 系统亮度（内置屏幕）

bool dl_system_brightness_get(CGDirectDisplayID display, float *value);
bool dl_system_brightness_set(CGDirectDisplayID display, float value);

CF_ASSUME_NONNULL_END

#endif
