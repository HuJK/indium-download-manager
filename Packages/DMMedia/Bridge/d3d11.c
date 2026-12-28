// Direct3D 11 and Media Foundation: Windows (videohardware.h). Every driver of a graphics card, whoever made it, decodes behind
// the one and encodes behind the other.
#define COBJMACROS
#include <initguid.h>
#include <dxgi.h>
#include <libavutil/opt.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "videohardware.h"

static bool decodes(uint32_t coded) { return coded == PIX_H264 || coded == PIX_HEVC || coded == PIX_VP9 || coded == PIX_AV1 || coded == PIX_MPEG2; }

// The system's choice, which is the first card. INDIUM_D3D11_ADAPTER: the one with that number (videotest.c says which there are).
static const char *device_name(int index) { return index == 0 ? getenv("INDIUM_D3D11_ADAPTER") : NULL; }

static const char *encoder(uint32_t coded) { return coded == PIX_H264 ? "h264_mf" : coded == PIX_HEVC ? "hevc_mf" : NULL; }

static void prepare(AVCodecContext *av, const struct encoder_setup *setup, bool exact) {
    av->pix_fmt = AV_PIX_FMT_NV12;
    // Windows' own encoder in software is no better than what is done without hardware. INDIUM_MF_SOFTWARE: for tests where
    // there is no graphics card.
    av_opt_set_int(av->priv_data, "hw_encoding", getenv("INDIUM_MF_SOFTWARE") == NULL, 0);
    av_opt_set(av->priv_data, "rate_control", exact ? "cbr" : setup->peak > setup->bitrate ? "pc_vbr" : "u_vbr", 0);
    // Each picture comes out before the next goes in, and none is left out.
    av->flags |= AV_CODEC_FLAG_LOW_DELAY;
    static const int profiles[] = {AV_PROFILE_H264_BASELINE, AV_PROFILE_H264_CONSTRAINED_BASELINE, AV_PROFILE_H264_MAIN, 0, AV_PROFILE_H264_HIGH};
    if (setup->coded == PIX_H264) av->profile = setup->profile >= 0 ? profiles[setup->profile] : AV_PROFILE_H264_HIGH;
}

static int in_order(const void *a, const void *b) { return strcmp(a, b); }

// Each card once and always in the same order: Windows lists one again for every other display there is (a remote one), and first
// the one whose display is the main one.
static const char *join_cards(char cards[][48], int count) {
    static char all[240];
    int length = 0;
    qsort(cards, (size_t)count, 48, in_order);
    for (int i = 0; i < count && length < (int)sizeof(all) - 52; i++)
        if (i == 0 || strcmp(cards[i], cards[i - 1]) != 0) length += snprintf(all + length, sizeof(all) - (size_t)length, "%s%s", length ? ", " : "", cards[i]);
    return length ? all : "Direct3D 11";
}

// All cards there are: Windows chooses the encoder, and does not say which of them it is on.
static const char *driver(void) {
    char cards[16][48];
    HMODULE const library = LoadLibraryA("dxgi.dll");
    HRESULT (WINAPI *create)(REFIID, void **) = library ? (HRESULT (WINAPI *)(REFIID, void **))(void (*)(void))GetProcAddress(library, "CreateDXGIFactory1") : NULL;
    IDXGIFactory1 *factory;
    if (!create || FAILED(create(&IID_IDXGIFactory1, (void **)&factory))) return "Direct3D 11";
    IDXGIAdapter1 *card;
    int count = 0;
    for (UINT i = 0; count < 16 && IDXGIFactory1_EnumAdapters1(factory, i, &card) == S_OK; i++) {
        DXGI_ADAPTER_DESC1 is;
        LARGE_INTEGER version = {0};
        if (SUCCEEDED(IDXGIAdapter1_GetDesc1(card, &is)) && !(is.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) && is.VendorId != 0x1414) {
            IDXGIAdapter1_CheckInterfaceSupport(card, &IID_IDXGIDevice, &version);
            snprintf(cards[count++], 48, "%04x:%04x %u.%u.%u.%u", is.VendorId, is.DeviceId, HIWORD(version.HighPart), LOWORD(version.HighPart), HIWORD(version.LowPart), LOWORD(version.LowPart));
        }
        IDXGIAdapter1_Release(card);
    }
    IDXGIFactory1_Release(factory);
    return join_cards(cards, count);
}

const struct video_hardware d3d11 = {
    .name = "Direct3D 11 and Media Foundation", .decodes = decodes, .device = AV_HWDEVICE_TYPE_D3D11VA, .device_name = device_name, .pictures = AV_PIX_FMT_D3D11,
    .encoder = encoder, .prepare = prepare, .driver = driver,
};
