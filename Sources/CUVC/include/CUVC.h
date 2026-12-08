// cuvc: UVCカメラの標準コントロールを読み書きする小さなライブラリ。
// macOS標準のIOKitだけを使う。カメラを open しないので、
// macOSのカメラドライバや他のアプリの映像ストリームと共存できる。

#ifndef CUVC_H
#define CUVC_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// GET 系の要求コード
#define CUVC_REQ_CUR 0x81
#define CUVC_REQ_MIN 0x82
#define CUVC_REQ_MAX 0x83
#define CUVC_REQ_RES 0x84
#define CUVC_REQ_DEF 0x87

// コントロールの所属先
#define CUVC_KIND_PU 0 // Processing Unit
#define CUVC_KIND_CT 1 // Camera Terminal

typedef struct cuvc_device cuvc_device_t;

typedef struct {
    const char *name;
    int kind;     // CUVC_KIND_PU / CUVC_KIND_CT
    int bit;      // bmControls のビット位置
    uint8_t sel;  // control selector
    uint8_t len;  // データ長（バイト）
    int sgn;      // 符号つきか
    int ranged;   // min/max を持つか
} cuvc_control_t;

// 対応コントロールの一覧
int cuvc_control_count(void);
const cuvc_control_t *cuvc_control_at(int index);
const cuvc_control_t *cuvc_find_control(const char *name);

// vendor/product ID でカメラを探して接続する。見つからなければ NULL。
// verbose != 0 なら構成情報を stdout に出す。
cuvc_device_t *cuvc_open(int vid, int pid, int verbose);
void cuvc_close(cuvc_device_t *dev);

// 最後の cuvc_open 失敗の理由
const char *cuvc_last_error(void);

// このカメラがそのコントロールを持っているか（1/0）
int cuvc_supported(const cuvc_device_t *dev, const cuvc_control_t *c);

// 読み書き。戻り値は 0 で成功、それ以外は IOReturn のエラーコード。
int cuvc_get(cuvc_device_t *dev, const cuvc_control_t *c, int req, long *out);
int cuvc_set(cuvc_device_t *dev, const cuvc_control_t *c, long value);

#ifdef __cplusplus
}
#endif

#endif
