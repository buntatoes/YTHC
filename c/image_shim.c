#include <png.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <turbojpeg.h>
#include <webp/decode.h>

static uint32_t *resize_cover_bgra(const uint8_t *src, int sw, int sh, int target_size) {
    if (!src || sw <= 0 || sh <= 0 || target_size <= 0)
        return NULL;

    uint32_t *dst = (uint32_t *)malloc((size_t)target_size * (size_t)target_size * sizeof(uint32_t));
    if (!dst)
        return NULL;

    /* Center-crop to square so wide 16:9 YouTube thumbnails fill square art slots cleanly. */
    int crop_size = sw < sh ? sw : sh;
    int crop_x = (sw - crop_size) / 2;
    int crop_y = (sh - crop_size) / 2;

    for (int dy = 0; dy < target_size; dy++) {
        double fy = ((double)dy + 0.5) * (double)crop_size / (double)target_size - 0.5 + (double)crop_y;
        int y0 = (int)fy;
        if (y0 < 0) y0 = 0;
        if (y0 >= sh) y0 = sh - 1;
        int y1 = y0 + 1 < sh ? y0 + 1 : y0;
        double wy = fy - (double)y0;
        if (wy < 0.0) wy = 0.0;
        if (wy > 1.0) wy = 1.0;

        for (int dx = 0; dx < target_size; dx++) {
            double fx = ((double)dx + 0.5) * (double)crop_size / (double)target_size - 0.5 + (double)crop_x;
            int x0 = (int)fx;
            if (x0 < 0) x0 = 0;
            if (x0 >= sw) x0 = sw - 1;
            int x1 = x0 + 1 < sw ? x0 + 1 : x0;
            double wx = fx - (double)x0;
            if (wx < 0.0) wx = 0.0;
            if (wx > 1.0) wx = 1.0;

            const uint8_t *p00 = src + ((size_t)y0 * (size_t)sw + (size_t)x0) * 4;
            const uint8_t *p10 = src + ((size_t)y0 * (size_t)sw + (size_t)x1) * 4;
            const uint8_t *p01 = src + ((size_t)y1 * (size_t)sw + (size_t)x0) * 4;
            const uint8_t *p11 = src + ((size_t)y1 * (size_t)sw + (size_t)x1) * 4;

            double w00 = (1.0 - wx) * (1.0 - wy);
            double w10 = wx * (1.0 - wy);
            double w01 = (1.0 - wx) * wy;
            double w11 = wx * wy;

            uint32_t b = (uint32_t)(p00[0] * w00 + p10[0] * w10 + p01[0] * w01 + p11[0] * w11 + 0.5);
            uint32_t g = (uint32_t)(p00[1] * w00 + p10[1] * w10 + p01[1] * w01 + p11[1] * w11 + 0.5);
            uint32_t r = (uint32_t)(p00[2] * w00 + p10[2] * w10 + p01[2] * w01 + p11[2] * w11 + 0.5);
            uint32_t a = (uint32_t)(p00[3] * w00 + p10[3] * w10 + p01[3] * w01 + p11[3] * w11 + 0.5);
            if (b > 255) b = 255;
            if (g > 255) g = 255;
            if (r > 255) r = 255;
            if (a > 255) a = 255;

            dst[(size_t)dy * (size_t)target_size + (size_t)dx] = (a << 24) | (r << 16) | (g << 8) | b;
        }
    }

    return dst;
}

uint32_t *ythc_decode_cover_argb(const uint8_t *data, size_t len, int target_size) {
    if (!data || len < 8 || target_size <= 0 || target_size > 1024)
        return NULL;

    /* 1. JPEG */
    if (len >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF) {
        tjhandle tj = tjInitDecompress();
        if (!tj)
            return NULL;
        int w = 0, h = 0, subsamp = 0, colorspace = 0;
        if (tjDecompressHeader3(tj, data, (unsigned long)len, &w, &h, &subsamp, &colorspace) == 0
            && w > 0 && h > 0 && w <= 8192 && h <= 8192) {
            uint8_t *raw = (uint8_t *)malloc((size_t)w * (size_t)h * 4);
            if (raw) {
                if (tjDecompress2(tj, data, (unsigned long)len, raw, w, 0, h, TJPF_BGRA, TJFLAG_FASTDCT) == 0) {
                    uint32_t *res = resize_cover_bgra(raw, w, h, target_size);
                    free(raw);
                    tjDestroy(tj);
                    return res;
                }
                free(raw);
            }
        }
        tjDestroy(tj);
        return NULL;
    }

    /* 2. PNG */
    if (len >= 8 && memcmp(data, "\x89PNG\r\n\x1a\n", 8) == 0) {
        png_image img;
        memset(&img, 0, sizeof(img));
        img.version = PNG_IMAGE_VERSION;
        if (png_image_begin_read_from_memory(&img, data, len) != 0
            && img.width > 0 && img.height > 0 && img.width <= 8192 && img.height <= 8192) {
            img.format = PNG_FORMAT_BGRA;
            uint8_t *raw = (uint8_t *)malloc((size_t)img.width * (size_t)img.height * 4);
            if (raw) {
                if (png_image_finish_read(&img, NULL, raw, 0, NULL) != 0) {
                    uint32_t *res = resize_cover_bgra(raw, (int)img.width, (int)img.height, target_size);
                    free(raw);
                    png_image_free(&img);
                    return res;
                }
                free(raw);
            }
            png_image_free(&img);
        }
        return NULL;
    }

    /* 3. WebP (RIFF....WEBP) */
    if (len >= 12 && memcmp(data, "RIFF", 4) == 0 && memcmp(data + 8, "WEBP", 4) == 0) {
        int w = 0, h = 0;
        uint8_t *raw = WebPDecodeBGRA(data, len, &w, &h);
        if (raw) {
            uint32_t *res = NULL;
            if (w > 0 && h > 0 && w <= 8192 && h <= 8192)
                res = resize_cover_bgra(raw, w, h, target_size);
            WebPFree(raw);
            return res;
        }
        return NULL;
    }

    return NULL;
}

void ythc_free_pixels(uint32_t *px) {
    free(px);
}
