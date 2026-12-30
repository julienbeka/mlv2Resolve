/*
 * Copyright (C) 2014 David Milligan
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the
 * Free Software Foundation, Inc.,
 * 51 Franklin Street, Fifth Floor,
 * Boston, MA  02110-1301, USA.
 */

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <dirent.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#ifndef _WIN32
#include <sys/param.h>
#include <unistd.h>
#include <wordexp.h>
#endif
#include <stddef.h>
#include <fuse.h>
#include "raw.h"
#include "mlv.h"
#include "dng.h"
#include "index.h"
#include "wav.h"
#include "stripes.h"
#include "cs.h"
#include "hdr.h"
#include "resource_manager.h"
#include "mlvfs.h"
#include "LZMA/LzmaLib.h"
#include "lj92.h"
#include "gif.h"
#include "histogram.h"
#include "patternnoise.h"
#include "focus_pixels.h"
#include "resolve_name.h"
#include "dual_iso_switch.h"
#include "sidecar.h"

static struct mlvfs mlvfs;

/* parsed --sampling-fix entries */
struct sampling_fix { char * name; int x, y; };
static struct sampling_fix * sampling_fixes = NULL;
static int sampling_fix_count = 0;
static char *mlvfs_real_root; /* defined below */

/** Strict "<digits>x<digits>" with both values in 1..16; 1 on success. */
static int parse_sampling_value(const char * s, int * x, int * y)
{
    if (!s || *s < '0' || *s > '9') return 0;
    char * end = NULL;
    errno = 0;
    long vx = strtol(s, &end, 10);
    if (errno || end == s || *end != 'x') return 0;
    const char * s2 = end + 1;
    if (*s2 < '0' || *s2 > '9') return 0;
    long vy = strtol(s2, &end, 10);
    if (errno || end == s2 || *end != 0) return 0;
    if (vx < 1 || vx > 16 || vy < 1 || vy > 16) return 0;
    *x = (int)vx; *y = (int)vy;
    return 1;
}

/**
 * Parses --sampling-fix=<MLV path>:<sx>x<sy>[,<path>:<sx>x<sy>...], e.g. "M25-1745.MLV:3x1", where the path is
 * relative to --mlv-dir. The path is split from the sampling at the last ':'. Malformed entries are reported
 * and skipped.
 */
static void parse_sampling_fixes(const char * spec)
{
    if (!spec || !*spec) return;
    char * copy = strdup(spec);
    if (!copy) return;
    char * save = NULL;
    for (char * item = strtok_r(copy, ",", &save); item; item = strtok_r(NULL, ",", &save))
    {
        char * colon = strrchr(item, ':');
        int x = 0, y = 0;
        if (!colon || colon == item || !parse_sampling_value(colon + 1, &x, &y))
        {
            err_printf("--sampling-fix: ignoring malformed entry \"%s\"\n", item);
            continue;
        }
        struct sampling_fix * grown = realloc(sampling_fixes, sizeof(*grown) * (sampling_fix_count + 1));
        if (!grown) break;
        sampling_fixes = grown;
        *colon = 0;
        while (*item == '/') item++; /* relative: leading slashes are not part of the path */
        sampling_fixes[sampling_fix_count].name = strdup(item);
        sampling_fixes[sampling_fix_count].x = x;
        sampling_fixes[sampling_fix_count].y = y;
        if (sampling_fixes[sampling_fix_count].name)
        {
            printf("sampling fix: %s -> %dx%d\n", item, x, y);
            sampling_fix_count++;
        }
    }
    free(copy);
    /* FUSE-T forks after this point: an unflushed stdout buffer would be written twice (child and parent) */
    fflush(stdout);
}

/** Path of mlv_filename below root ("" when equal), or NULL when it is not inside root. */
static const char * path_below(const char * mlv_filename, const char * root)
{
    if (!root || !*root) return NULL;
    size_t n = strlen(root);
    while (n > 1 && root[n - 1] == '/') n--;
    if (strncmp(mlv_filename, root, n) != 0 || (mlv_filename[n] != '/' && mlv_filename[n] != 0)) return NULL;
    const char * rel = mlv_filename + n;
    while (*rel == '/') rel++;
    return rel;
}

static int find_sampling_fix(const char * rel, struct frame_headers * frame_headers)
{
    if (!rel) return 0;
    for (int i = 0; i < sampling_fix_count; i++)
    {
        if (!strcasecmp(sampling_fixes[i].name, rel))
        {
            frame_headers->sampling_fix_x = sampling_fixes[i].x;
            frame_headers->sampling_fix_y = sampling_fixes[i].y;
            return 1;
        }
    }
    return 0;
}

/**
 * Sets frame_headers->sampling_fix_x/y when --sampling-fix names this MLV by its path relative to --mlv-dir
 * (case-insensitive, like APFS). MLV paths are built from --mlv-dir, so a prefix strip suffices; the realpath
 * against the resolved root is the fallback.
 */
static void apply_sampling_fix(const char * mlv_filename, struct frame_headers * frame_headers)
{
    if (!sampling_fix_count || !mlv_filename) return;
    if (find_sampling_fix(path_below(mlv_filename, mlvfs.mlv_path), frame_headers)) return;
    char real[PATH_MAX];
    if (mlvfs_real_root && realpath(mlv_filename, real))
        find_sampling_fix(path_below(real, mlvfs_real_root), frame_headers);
}

#ifdef _WIN32

#include <io.h>
#include <direct.h>

int pread(int fh, void *buf, size_t size, long offset)
{
    off_t pos = lseek(fh, 0, SEEK_CUR);
    lseek(fh, offset, SEEK_SET);
    int res = read(fh, buf, (unsigned int)size);
    lseek(fh, pos, SEEK_SET);

    return res;
}

int pwrite(int fh, void *buf, size_t size, long offset)
{
    off_t pos = lseek(fh, 0, SEEK_CUR);
    lseek(fh, offset, SEEK_SET);
    int res = write(fh, buf, (unsigned int)size);
    lseek(fh, pos, SEEK_SET);

    return res;
}

int truncate(char *file, size_t length)
{
    LARGE_INTEGER large;
    large.QuadPart = length;

    HANDLE fh = CreateFile(file, GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);

    if (fh == INVALID_HANDLE_VALUE)
    {
        return 1;
    }

    if (SetFilePointerEx(fh, large, NULL, FILE_BEGIN) == 0 || SetEndOfFile(fh) == 0)
    {
        CloseHandle(fh);
        return 1;
    }

    CloseHandle(fh);
    return 0;
}

/* visual studio compilers for win32 offer a C exception handling. make use of it to reduce risk of severe crashes. */
#define TRY_WRAP(code) __try { code } __except(ExceptionFilter(__FUNCTION__,__LINE__,GetExceptionCode(), GetExceptionInformation())) { return -ENOENT; }

int ExceptionFilter(const char *func, unsigned int line, unsigned int code, struct _EXCEPTION_POINTERS *info)
{
    fprintf(stderr, "%s(%d): caught exception 0x%08X at address 0x%08llX\n", func, line, code, (uint64_t)info->ExceptionRecord->ExceptionAddress);
    return EXCEPTION_EXECUTE_HANDLER;
}

static timestruc_t timeToTimestruct(time_t t)
{
    timestruc_t ts;
    
    ts.tv_nsec = 0;
    ts.tv_sec = t;
    
    return ts;
}

#else

#define TRY_WRAP(code) code

#endif


double * get_raw2evf(int black)
{
    static int initialized = 0;
    static double raw2ev_base[16384 + MAX_BLACK];
    
    if(!initialized)
    {
        memset(raw2ev_base, 0, MAX_BLACK * sizeof(int));
        int i;
        for (i = 0; i < 16384; i++)
        {
            raw2ev_base[i + MAX_BLACK] = log2(i) * EV_RESOLUTION;
        }
        initialized = 1;
    }
    
    if(black > MAX_BLACK)
    {
        err_printf("Black level too large for processing\n");
        return NULL;
    }
    double * raw2ev = &(raw2ev_base[MAX_BLACK - black]);
    
    return raw2ev;
}

int * get_raw2ev(int black)
{
    
    static int initialized = 0;
    static int raw2ev_base[16384 + MAX_BLACK];
    
    if(!initialized)
    {
        memset(raw2ev_base, 0, MAX_BLACK * sizeof(int));
        int i;
        for (i = 0; i < 16384; i++)
        {
            raw2ev_base[i + MAX_BLACK] = (int)(log2(i) * EV_RESOLUTION);
        }
        initialized = 1;
    }
    
    if(black > MAX_BLACK)
    {
        err_printf("Black level too large for processing\n");
        return NULL;
    }
    int * raw2ev = &(raw2ev_base[MAX_BLACK - black]);
    
    return raw2ev;
}

int * get_ev2raw()
{
    static int initialized = 0;
    static int _ev2raw[24*EV_RESOLUTION];
    int* ev2raw = _ev2raw + 10*EV_RESOLUTION;
    if(!initialized)
    {
        int i;
        for (i = -10*EV_RESOLUTION; i < 14*EV_RESOLUTION; i++)
        {
            ev2raw[i] = (int)(pow(2, (float)i / EV_RESOLUTION));
        }
        initialized = 1;
    }
    return ev2raw;
}

/**
 * Determines if a string ends in some string
 */
int string_ends_with(const char *source, const char *ending)
{
    if(source == NULL || ending == NULL) return 0;
    if(strlen(source) <= 0) return 0;
    if(strlen(source) < strlen(ending)) return 0;
    return !filename_strcmp(source + strlen(source) - strlen(ending), ending);
}

/**
 * Make sure you free() the result!!!
 */
static char * copy_string(const char * source)
{
    size_t size = strlen(source) + 1;
    char *copy = malloc(sizeof(char) * size);
    if(copy)
    {
        strncpy(copy, source, size);
    }
    else
    {
        int err = errno;
        err_printf("malloc error: %s\n", strerror(err));
    }
    return copy;
}

/**
 * Make sure you free() the result!!!
 */
static char * concat_string(const char * str1, const char * str2)
{
    size_t size = strlen(str1) + strlen(str2) + 1;
    char *copy = malloc(sizeof(char) * size);
    if(copy)
    {
        sprintf(copy, "%s%s", str1, str2);
    }
    else
    {
        int err = errno;
        err_printf("malloc error: %s\n", strerror(err));
    }
    return copy;
}

/**
 * Make sure you free() the result!!!
 */
static char * concat_string3(const char * str1, const char * str2, const char * str3)
{
    size_t size = strlen(str1) + strlen(str2) + strlen(str3) + 1;
    char *copy = malloc(sizeof(char) * size);
    if(copy)
    {
        sprintf(copy, "%s%s%s", str1, str2, str3);
    }
    else
    {
        int err = errno;
        err_printf("malloc error: %s\n", strerror(err));
    }
    return copy;
}

static char * path_append(const char * path1, const char * path2)
{
	if (path1 == NULL || path2 == NULL) return NULL;
	if (string_ends_with(path1, "/") || string_ends_with(path1, "\\"))
	{
		if (path2[0] == '/' || path2[0] == '\\')
		{
			return concat_string(path1, path2 + 1);
		}
		else
		{
			return concat_string(path1, path2);
		}
	}
	else
	{
		if (path2[0] == '/' || path2[0] == '\\')
		{
			return concat_string(path1, path2);
		}
		else
		{
			return concat_string3(path1, DIR_SEP_STR, path2);
		}
	}
}

static char *path_slashfix(char *path)
{
    char *pos = path;

    while (pos)
    {
        pos = find_first_separator(pos);

        if (pos)
        {
            *pos = DIR_SEP_CHAR;
            pos++;
        }
    }

    return path;
}

/**
 * Parse the frame number out of a file path and return it as an integer
 * @param path The virtual file path of the DNG
 * @return The frame number for that DNG
 */
static int get_mlv_frame_number(const char *path)
{
    int result = 0;
    char *temp = copy_string(path);
    char *dot = strrchr(temp, '.');
    if(dot > temp + 6)
    {
        *dot = '\0';
        result = atoi(dot - 6);
    }
    free(temp);
    return result;
}

/**
 * Make sure you free() the result!!!
 */
static char * mlv_read_debug_log(const char *mlv_filename)
{
    FILE **chunk_files = NULL;
    uint32_t chunk_count = 0;
    
    chunk_files = mlvfs_load_chunks(mlv_filename, &chunk_count);
    if(!chunk_files || !chunk_count)
    {
        return NULL;
    }
    
    mlv_xref_hdr_t *block_xref = get_index(mlv_filename);
    if (!block_xref)
    {
        mlvfs_close_chunks(chunk_files, chunk_count);
        return NULL;
    }
    mlv_xref_t *xrefs = (mlv_xref_t *)&(((uint8_t*)block_xref)[sizeof(mlv_xref_hdr_t)]);
    
    mlv_hdr_t mlv_hdr;
    mlv_debg_hdr_t debg_hdr;
    uint32_t hdr_size;
    char * result = NULL;

    for(uint32_t block_xref_pos = 0; block_xref_pos < block_xref->entryCount; block_xref_pos++)
    {
        /* get the file and position of the next block */
        uint32_t in_file_num = xrefs[block_xref_pos].fileNumber;
        int64_t position = xrefs[block_xref_pos].frameOffset;
        
        /* select file */
        FILE *in_file = chunk_files[in_file_num];
        
        if(xrefs[block_xref_pos].frameType == MLV_FRAME_UNSPECIFIED)
        {
            file_set_pos(in_file, position, SEEK_SET);
            if(fread(&mlv_hdr, sizeof(mlv_hdr_t), 1, in_file))
            {
                file_set_pos(in_file, position, SEEK_SET);
                if(!memcmp(mlv_hdr.blockType, "DEBG", 4))
                {
                    hdr_size = MIN(sizeof(mlv_debg_hdr_t), mlv_hdr.blockSize);
                    if(fread(&debg_hdr, hdr_size, 1, in_file))
                    {
                        char * temp = NULL;
                        if(result)
                        {
                            size_t current_size = strlen(result);
                            result = realloc(result, current_size + debg_hdr.length + 1);
                            temp = result + current_size;
                        }
                        else
                        {
                            result = malloc(debg_hdr.length + 1);
                            temp = result;
                        }
                        if(result)
                        {
                            if(fread(temp, debg_hdr.length, 1, in_file))
                            {
                                //make sure the string is terminated
                                if(temp[debg_hdr.length - 1] != 0)
                                {
                                    temp[debg_hdr.length] = 0;
                                }
                            }
                        }
                        else
                        {
                            int err = errno;
                            err_printf("malloc error: %s\n", strerror(err));
                        }
                    }
                }
            }
            if(ferror(in_file))
            {
                int err = errno;
                err_printf("fread error: %s\n", strerror(err));
            }
        }
    }

    free(block_xref);
    mlvfs_close_chunks(chunk_files, chunk_count);

    return result;
}

/**
 * Retrieves all the mlv headers associated a particular video frame
 * @param path The path to the MLV file containing the video frame
 * @param index The index of the video frame
 * @param frame_headers [out] All of the MLV blocks associated with the frame
 * @return 1 if successful, 0 otherwise
 */
int mlv_get_frame_headers(const char *mlv_filename, int index, struct frame_headers * frame_headers)
{
    FILE **chunk_files = NULL;
    uint32_t chunk_count = 0;

    chunk_files = mlvfs_load_chunks(mlv_filename, &chunk_count);
    if(!chunk_files || !chunk_count)
    {
        return 0;
    }

    memset(frame_headers, 0, sizeof(struct frame_headers));

    mlv_xref_hdr_t *block_xref = get_index(mlv_filename);
    if (!block_xref)
    {
        mlvfs_close_chunks(chunk_files, chunk_count);
        return 0;
    }

    mlv_xref_t *xrefs = (mlv_xref_t *)&(((uint8_t*)block_xref)[sizeof(mlv_xref_hdr_t)]);

    int found = 0;
    int rawi_found = 0;
    uint32_t vidf_counter = 0;
    mlv_hdr_t mlv_hdr;
    uint32_t hdr_size;

    for(uint32_t block_xref_pos = 0; (block_xref_pos < block_xref->entryCount) && !found; block_xref_pos++)
    {
        /* get the file and position of the next block */
        uint32_t in_file_num = xrefs[block_xref_pos].fileNumber;
        int64_t position = xrefs[block_xref_pos].frameOffset;

        /* select file */
        FILE *in_file = chunk_files[in_file_num];

        switch(xrefs[block_xref_pos].frameType)
        {
            case MLV_FRAME_VIDF:
                //Matches to number in sequence rather than frameNumber in header for consistency with readdir
                if(index == vidf_counter)
                {
                    found = 1;
                    frame_headers->fileNumber = in_file_num;
                    frame_headers->position = position;
                    file_set_pos(in_file, position, SEEK_SET);
                    fread(&mlv_hdr, sizeof(mlv_hdr_t), 1, in_file);
                    file_set_pos(in_file, position, SEEK_SET);
                    hdr_size = MIN(sizeof(mlv_vidf_hdr_t), mlv_hdr.blockSize);
                    fread(&frame_headers->vidf_hdr, hdr_size, 1, in_file);
                }
                else
                {
                    vidf_counter++;
                }
                break;

            case MLV_FRAME_AUDF:
                break;

            case MLV_FRAME_UNSPECIFIED:
            default:
                file_set_pos(in_file, position, SEEK_SET);
                if(fread(&mlv_hdr, sizeof(mlv_hdr_t), 1, in_file))
                {
                    file_set_pos(in_file, position, SEEK_SET);
                    if(!memcmp(mlv_hdr.blockType, "MLVI", 4))
                    {
                        hdr_size = MIN(sizeof(mlv_file_hdr_t), mlv_hdr.blockSize);
                        fread(&frame_headers->file_hdr, hdr_size, 1, in_file);
                    }
                    else if(!memcmp(mlv_hdr.blockType, "RTCI", 4))
                    {
                        hdr_size = MIN(sizeof(mlv_rtci_hdr_t), mlv_hdr.blockSize);
                        fread(&frame_headers->rtci_hdr, hdr_size, 1, in_file);
                    }
                    else if(!memcmp(mlv_hdr.blockType, "IDNT", 4))
                    {
                        hdr_size = MIN(sizeof(mlv_idnt_hdr_t), mlv_hdr.blockSize);
                        fread(&frame_headers->idnt_hdr, hdr_size, 1, in_file);
                    }
                    else if(!memcmp(mlv_hdr.blockType, "RAWI", 4))
                    {
                        hdr_size = MIN(sizeof(mlv_rawi_hdr_t), mlv_hdr.blockSize);
                        if(fread(&frame_headers->rawi_hdr, hdr_size, 1, in_file))
                        {
                            rawi_found = 1;
                        }
                    }
                    else if(!memcmp(mlv_hdr.blockType, "EXPO", 4))
                    {
                        hdr_size = MIN(sizeof(mlv_expo_hdr_t), mlv_hdr.blockSize);
                        fread(&frame_headers->expo_hdr, hdr_size, 1, in_file);
                    }
                    else if(!memcmp(mlv_hdr.blockType, "LENS", 4))
                    {
                        hdr_size = MIN(sizeof(mlv_lens_hdr_t), mlv_hdr.blockSize);
                        fread(&frame_headers->lens_hdr, hdr_size, 1, in_file);
                    }
                    else if(!memcmp(mlv_hdr.blockType, "WBAL", 4))
                    {
                        hdr_size = MIN(sizeof(mlv_wbal_hdr_t), mlv_hdr.blockSize);
                        fread(&frame_headers->wbal_hdr, hdr_size, 1, in_file);
                    }
                    else if(!memcmp(mlv_hdr.blockType, "RAWC", 4))
                    {
                        hdr_size = MIN(sizeof(mlv_rawc_hdr_t), mlv_hdr.blockSize);
                        fread(&frame_headers->rawc_hdr, hdr_size, 1, in_file);
                    }
                }
        }
        
        if(ferror(in_file))
        {
            int err = errno;
            err_printf("%s: fread error: %s\n", mlv_filename, strerror(err));
        }
    }
    
    if(found && !rawi_found)
    {
        err_printf("%s: Error reading frame headers: no rawi block was found\n", mlv_filename);
    }
    
    if(!found)
    {
        err_printf("%s: Error reading frame headers: vidf block for frame %d was not found\n", mlv_filename, index);
    }
    
    free(block_xref);
    mlvfs_close_chunks(chunk_files, chunk_count);

    if (found && rawi_found) apply_sampling_fix(mlv_filename, frame_headers);
    return found && rawi_found;
}

/**
 * Retrieves and unpacks image data for a requested section of a video frame
 * @param frame_headers The MLV blocks associated with the frame
 * @param file The file containing the frame data
 * @param output_buffer [out] The buffer to write the result into
 * @param offset The offset into the frame to retrieve
 * @param max_size The amount of frame data to read
 * @return the number of bytes retrieved, or 0 if failure.
 */
size_t get_image_data(struct frame_headers * frame_headers, FILE * file, uint8_t * output_buffer, off_t offset, size_t max_size)
{
    int lzma_compressed = frame_headers->file_hdr.videoClass & MLV_VIDEO_CLASS_FLAG_LZMA;
    int lj92_compressed = frame_headers->file_hdr.videoClass & MLV_VIDEO_CLASS_FLAG_LJ92;
    size_t result = 0;
    int bpp = frame_headers->rawi_hdr.raw_info.bits_per_pixel;
    uint64_t pixel_start_index = MAX(0, offset) / 2; //lets hope offsets are always even for now
    uint64_t pixel_start_address = pixel_start_index * bpp / 16;
    size_t output_size = max_size - (offset < 0 ? (size_t)(-offset) : 0);
    uint64_t pixel_count = output_size / 2;
    uint64_t packed_size = (pixel_count + 2) * bpp / 16;
    if(lzma_compressed || lj92_compressed)
    {
        file_set_pos(file, frame_headers->position + frame_headers->vidf_hdr.frameSpace + sizeof(mlv_vidf_hdr_t), SEEK_SET);
        size_t frame_size = frame_headers->vidf_hdr.blockSize - (frame_headers->vidf_hdr.frameSpace + sizeof(mlv_vidf_hdr_t));
        uint8_t * frame_buffer = malloc(frame_size);
        if (!frame_buffer)
        {
            return 0;
        }
        
        size_t frame_read = fread(frame_buffer, sizeof(uint8_t), frame_size, file);
        if(ferror(file))
        {
            int err = errno;
            err_printf("fread error: %s\n", strerror(err));
        }
        else if(frame_read != frame_size)
        {
            /* e.g. a clip cut off by a full card: never decode the uninitialised rest of the buffer */
            err_printf("short frame read: %zu of %zu bytes\n", frame_read, frame_size);
        }
        else
        {
            if(lzma_compressed)
            {
                size_t lzma_out_size = *(uint32_t *)frame_buffer;
                size_t lzma_in_size = frame_size - LZMA_PROPS_SIZE - 4;
                size_t lzma_props_size = LZMA_PROPS_SIZE;
                uint8_t *lzma_out = malloc(lzma_out_size);
                
                int ret = LzmaUncompress(lzma_out, &lzma_out_size,
                                         &frame_buffer[4 + LZMA_PROPS_SIZE], &lzma_in_size,
                                         &frame_buffer[4], lzma_props_size);
                if(ret == SZ_OK)
                {
                    result = dng_get_image_data(frame_headers, (uint16_t*)lzma_out, output_buffer, offset, max_size);
                }
                else
                {
                    err_printf("LZMA Failed!\n");
                }
            }
            else if(lj92_compressed)
            {
                /* Decode as in MLV App (https://github.com/ilia3101/MLV-App, src/mlv/video_mlv.c, GPL-3.0-or-later).
                 * Current Magic Lantern lossless: the VIDF payload is a plain LJ92 stream (no size
                 * prefix, no tiling); ML writes each Bayer row as N/2 columns x 2 components, so the
                 * decoded interleaved samples are already the raw frame in row-major order. */
                lj92 handle;
                int lj92_width = 0;
                int lj92_height = 0;
                int lj92_bitdepth = 0;
                int lj92_components = 0;
                size_t frame_bytes = (size_t)frame_headers->rawi_hdr.xRes * frame_headers->rawi_hdr.yRes * sizeof(uint16_t);
                
                int ret = lj92_open(&handle, frame_buffer, (int)frame_size, &lj92_width, &lj92_height, &lj92_bitdepth, &lj92_components);
                if(ret == LJ92_ERROR_NONE)
                {
                    size_t out_pixels = (size_t)lj92_width * lj92_height * lj92_components;
                    if(out_pixels * sizeof(uint16_t) != frame_bytes)
                    {
                        err_printf("LJ92: decoded size %dx%dx%d does not match RAWI %dx%d\n", lj92_width, lj92_height, lj92_components,
                                   frame_headers->rawi_hdr.xRes, frame_headers->rawi_hdr.yRes);
                        ret = LJ92_ERROR_CORRUPT;
                    }
                    uint16_t *decompressed = ret == LJ92_ERROR_NONE ? malloc(out_pixels * sizeof(uint16_t)) : NULL;
                    if(ret == LJ92_ERROR_NONE && !decompressed)
                    {
                        err_printf("LJ92 malloc failed!\n");
                        ret = LJ92_ERROR_NO_MEMORY;
                    }
                    if(ret == LJ92_ERROR_NONE)
                    {
                        ret = lj92_decode(handle, decompressed, (int)out_pixels, 0, NULL, 0);
                    }
                    lj92_close(handle);
                    
                    if(ret == LJ92_ERROR_NONE && offset >= 0 && (size_t)offset < frame_bytes)
                    {
                        size_t copy_size = MIN(max_size, frame_bytes - (size_t)offset);
                        memcpy(output_buffer, (uint8_t *)decompressed + offset, copy_size);
                        result = copy_size;
                    }
                    else if(ret != LJ92_ERROR_NONE)
                    {
                        err_printf("LJ92: Failed (%d)\n", ret);
                    }
                    free(decompressed);
                }
                else
                {
                    err_printf("LJ92: Failed (%d)\n", ret);
                }
            }
        }
        free(frame_buffer);
    }
    else
    {
        uint16_t * packed_bits = calloc((size_t)(packed_size * 2), 1);
        if(packed_bits)
        {
            
            file_set_pos(file, frame_headers->position + frame_headers->vidf_hdr.frameSpace + sizeof(mlv_vidf_hdr_t) + pixel_start_address * 2, SEEK_SET);
            fread(packed_bits, sizeof(uint16_t), (size_t)packed_size, file);
            if(ferror(file))
            {
                int err = errno;
                err_printf("fread error: %s\n", strerror(err));
            }
            else
            {
                result = dng_get_image_data(frame_headers, packed_bits, output_buffer, offset, max_size);
            }
            free(packed_bits);
        }
    }
    return result;
}

/**
 * Generates a customizable virtual name for the MLV file (for the virtual directory)
 * Make sure you free() the result!!!
 * @param path The virtual path
 * @param mlv_basename [out] The MLV basename
 * @return 1 if successful, 0 otherwise
 */
static int get_mlv_basename(const char *path, char ** mlv_basename)
{
    if(!(string_ends_with(path, ".MLV") || string_ends_with(path, ".mlv"))) return 0;
    char *temp = copy_string(path);
    const char *start = find_last_separator(temp) ? find_last_separator(temp) + 1 : temp;
    char *dot = strrchr(start, '.');
    if(dot == NULL) { free(temp); return 0; }
    *dot = '\0';
    struct frame_headers frame_headers;
    if(mlvfs.name_scheme == 1 && mlv_get_frame_headers(path, 0, &frame_headers))
    {
        *mlv_basename =  malloc(sizeof(char) * (strlen(start) + 1024));
        sprintf(*mlv_basename, "%s%s_1_%d-%02d-%02d_%04d_C%04d", start, dot + 1, 1900 + frame_headers.rtci_hdr.tm_year, frame_headers.rtci_hdr.tm_mon + 1, frame_headers.rtci_hdr.tm_mday, 1, 0);
    }
    else
    {
        *mlv_basename = copy_string(start);
    }
    free(temp);
    return 1;
}

/**
 * Generates a customizable virtual name for the MLV file (for the virtual directory)
 * Make sure you free() the result!!!
 * @param path The virtual path
 * @param mlv_basename [out] The MLV basename
 * @return 1 if successful, 0 otherwise
 */
static int get_mlv_name_from_basename(const char *path, char ** mlv_name)
{
    if(mlvfs.name_scheme == 1)
    {
        char * result = NULL;
        char * ext = NULL;
        if(resolve_name_match(path, &result, &ext))
        {
            *mlv_name = concat_string3(result, ".", ext);
            free(ext);
            free(result);
            return 1;
        }
        else
        {
            return 0;
        }
    }
    else
    {
        *mlv_name = copy_string(path);
        return 1;
    }
    return 0;
}


static int is_mlv_file(char *filename)
{
    if (string_ends_with(filename, ".MLV") || string_ends_with(filename, ".mlv"))
    {
        /* just treat as if it were existing. will fail later */
        // struct STAT64 mlv_stat;
        // if (STAT64(filename, &mlv_stat) == 0)
        {
            return 1;
        }
    }
    return 0;
}

/**
 * check if the given path is within a MLV file or a MLV itself
 * Make sure you free() the result
 * @return 1 if the real path is a MLV or inside a MLV, 0 otherwise
 */
static int mlvfs_resolve_path(const char *path, char **mlv_file, char **path_in_mlv)
{
    if(strstr(path,"/._")) return 0;
    int ret = 0;
    int done = 0;
    const char *current_token = path;
    char *current_path = malloc(strlen(path) + 16);
    current_path[0] = 0;
    
    while (!done)
    {
        /* skip leading slashes */
        while (find_first_separator(current_token) == current_token)
        {
            current_token++;
        }
        
        /* check if the current path is already a valid MLV */
        char *mlv_file_check = path_append(mlvfs.mlv_path, path_slashfix(current_path));
        char *mlv_name = NULL;
        
        if (mlvfs.name_scheme && get_mlv_name_from_basename(path_slashfix(current_path), &mlv_name))
        {
            *mlv_file = path_append(mlvfs.mlv_path, mlv_name);
            *path_in_mlv = copy_string(current_token);
            done = 1;
            ret = 1;
            free(mlv_name);
        }
        else if (is_mlv_file(mlv_file_check))
        {
            /* ok, return MLV path and virtual file path (or empty) */
            *mlv_file = path_append(mlvfs.mlv_path, path_slashfix(current_path));
            *path_in_mlv = copy_string(current_token);
            done = 1;
            ret = 1;
        }
        else if (*current_token == 0)
        {
            /* no more tokens, its not a virtual file */
            done = 1;
        }
        else
        {
            /* no slash in the front */
            if (strlen(current_path) != 0)
            {
                strcat(current_path, DIR_SEP_STR);
            }
            
            /* is there another slash? */
            char *token_end = find_first_separator((const char*)current_token);
            if (token_end)
            {
                /* yes, add token until slash */
                uint32_t length = (uint32_t)((uintmax_t)token_end - (uintmax_t)current_token);
                strncat(current_path, current_token, length);
                current_token = token_end + 1;
            }
            else
            {
                /* no, add remaining token */
                strcat(current_path, current_token);
                current_token += strlen(current_token);
            }
        }
        free(mlv_file_check);
    }
    
    free(current_path);
    
    return ret;
}

static void check_mld_exists(char * path)
{
    char *temp = copy_string(path);
    char *mld_ext = strstr(temp, ".MLD");

    if(mld_ext != NULL)
    {
        *(mld_ext + 4) = 0x0;
        struct stat mld_stat;
        if(stat(temp, &mld_stat))
        {
#ifdef _WIN32
            mkdir(temp);
#else
            mkdir(temp, 0777);
#endif
        }
    }
    free(temp);
}

static void deflicker(struct frame_headers * frame_headers, int target, uint16_t * data, size_t size)
{
    uint16_t black = frame_headers->rawi_hdr.raw_info.black_level;
    uint16_t white = (1 << frame_headers->rawi_hdr.raw_info.bits_per_pixel) + 1;
    
    struct histogram * hist = hist_create(white);
    hist_add(hist, data + 1, (uint32_t)((size -  1) / 2), 1);
    uint16_t median = hist_median(hist);
    double correction = log2((double) (target - black) / (median - black));
    frame_headers->rawi_hdr.raw_info.exposure_bias[0] = correction * 10000;
    frame_headers->rawi_hdr.raw_info.exposure_bias[1] = 10000;
}

static int process_frame(struct image_buffer * image_buffer)
{
    int frame_ok = 1;
    char * mlv_filename = NULL;
    char * path_in_mlv = NULL;
    const char * path = image_buffer->dng_filename;
    
    if(string_ends_with(path, ".dng") && mlvfs_resolve_path(path, &mlv_filename, &path_in_mlv))
    {
        int frame_number = get_mlv_frame_number(path);
        struct frame_headers frame_headers;
        if(mlv_get_frame_headers(mlv_filename, frame_number, &frame_headers))
        {
            FILE **chunk_files = NULL;
            uint32_t chunk_count = 0;
            
            chunk_files = mlvfs_load_chunks(mlv_filename, &chunk_count);
            if(!chunk_files || !chunk_count)
            {
                free(mlv_filename);
                return 0;
            }
            
            /* one snapshot per frame: a live switch (SIGUSR1/SIGUSR2) never mixes modes within a frame */
            int dual_iso = image_buffer->dual_iso;

            image_buffer->size = dng_get_image_size(&frame_headers);
            image_buffer->data = (uint16_t*)malloc(image_buffer->size);
            image_buffer->header_size = dng_get_header_size();
            image_buffer->header = (uint8_t*)malloc(image_buffer->header_size);
            
            char * mlv_basename = NULL;
            size_t image_bytes = 0;
            if(image_buffer->data && image_buffer->header)
            {
                image_bytes = get_image_data(&frame_headers, chunk_files[frame_headers.fileNumber], (uint8_t*) image_buffer->data, 0, image_buffer->size);
            }
            if(image_bytes == 0)
            {
                /* leave data NULL so the read handler returns -EIO instead of serving uninitialised memory */
                err_printf("%s: frame %d could not be decoded\n", mlv_filename, frame_number);
                free(image_buffer->data);
                image_buffer->data = NULL;
                free(image_buffer->header);
                image_buffer->header = NULL;
                frame_ok = 0;
                goto frame_done;
            }
            
            mlv_basename = copy_string(image_buffer->dng_filename);
            if(mlv_basename != NULL)
            {
                char * dir = find_last_separator(mlv_basename);
                if(dir != NULL) *dir = 0;
            }
            
            if(mlvfs.deflicker) deflicker(&frame_headers, mlvfs.deflicker, image_buffer->data, image_buffer->size);
            dng_get_header_data(&frame_headers, image_buffer->header, 0, image_buffer->header_size, 0, mlv_basename);
            
            if(mlvfs.fix_pattern_noise)
            {
                fix_pattern_noise((int16_t*)image_buffer->data, frame_headers.rawi_hdr.xRes, frame_headers.rawi_hdr.yRes, frame_headers.rawi_hdr.raw_info.white_level, 0);
            }
            
            /* Focus pixels are fixed before any dual ISO processing, as MLV App does, using the
               .fpm maps from --fpm-dir (the legacy cs.c fix_focus_pixels is no longer used). */
            if(!mlvfs.no_focus_pixels)
            {
                int fpm_count = fpm_fix(image_buffer->data, frame_headers.rawi_hdr.xRes, frame_headers.rawi_hdr.yRes,
                                        frame_headers.idnt_hdr.cameraModel, frame_headers.vidf_hdr.panPosX, frame_headers.vidf_hdr.panPosY,
                                        mlvfs.fpm_dir, frame_headers.rawi_hdr.raw_info.width, frame_headers.rawi_hdr.raw_info.height,
                                        frame_headers.rawi_hdr.raw_info.black_level, dual_iso != 0);
                if(fpm_first_time(mlv_filename))
                {
                    fprintf(stderr, "%s: focus pixels: %d corrected\n", mlv_filename, fpm_count);
                }
            }

            int is_dual_iso = 0;
            if(dual_iso == 1)
            {
                is_dual_iso = hdr_convert_data(&frame_headers, image_buffer->data, 0, image_buffer->size);
            }
            else if(dual_iso == 2)
            {
                is_dual_iso = cr2hdr20_convert_data(&frame_headers, image_buffer->data, mlvfs.hdr_interpolation_method, !mlvfs.hdr_no_fullres, !mlvfs.hdr_no_alias_map, mlvfs.chroma_smooth, mlvfs.fix_bad_pixels);
            }
            
            if(is_dual_iso)
            {
                //redo the dng header b/c white and black levels will be different
                dng_get_header_data(&frame_headers, image_buffer->header, 0, image_buffer->size, 0, mlv_basename);
            }
            else if(mlvfs.fix_bad_pixels)
            {
                fix_bad_pixels(&frame_headers, image_buffer->data, mlvfs.fix_bad_pixels == 2, is_dual_iso);
            }
            
            if(mlvfs.chroma_smooth && dual_iso != 2)
            {
                chroma_smooth(&frame_headers, image_buffer->data, mlvfs.chroma_smooth);
            }
            
            if(mlvfs.fix_stripes)
            {
                struct stripes_correction * correction = stripes_get_correction(mlv_filename);
                if(correction == NULL)
                {
                    correction = stripes_new_correction(mlv_filename);
                    if(correction)
                    {
                        stripes_compute_correction(&frame_headers, correction, image_buffer->data, 0, image_buffer->size / 2);
                    }
                    else
                    {
                        int err = errno;
                        err_printf("malloc error: %s\n", strerror(err));
                    }
                }
                stripes_apply_correction(&frame_headers, correction, image_buffer->data, 0, image_buffer->size / 2);
            }
        frame_done:
            mlvfs_close_chunks(chunk_files, chunk_count);
            free(mlv_basename);
        }
        free(mlv_filename);
        free(path_in_mlv);
    }
    return frame_ok;
}

int create_preview(struct image_buffer * image_buffer)
{
    char * mlv_filename = NULL;
    char * path_in_mlv = NULL;
    const char * path = image_buffer->dng_filename;
    
    if(string_ends_with(path, ".gif") && mlvfs_resolve_path(path, &mlv_filename, &path_in_mlv))
    {
        struct frame_headers frame_headers;
        if(mlv_get_frame_headers(mlv_filename, 0, &frame_headers))
        {
            image_buffer->size = gif_get_size(&frame_headers);
            image_buffer->data = (uint16_t*)malloc(image_buffer->size);
            image_buffer->header_size = 0;
            image_buffer->header = NULL;
            gif_get_data(mlv_filename, (uint8_t*)image_buffer->data, 0, image_buffer->size);
        }
        free(mlv_filename);
        free(path_in_mlv);
    }
    return 1;
}

#define appledouble_subject sidecar_appledouble_subject

/* realpath of --mlv-dir, resolved once at startup: nothing outside it is ever served or written */
static char *mlvfs_real_root = NULL;

/* 1 if `real` (an existing path) resolves inside the shoot folder; a missing path counts as inside */
static int real_inside_shoot(const char *real)
{
    if (!real || !mlvfs_real_root) return 0;
    char buf[PATH_MAX];
    if (!realpath(real, buf)) return errno == ENOENT || errno == ENOTDIR;
    size_t n = strlen(mlvfs_real_root);
    return strncmp(buf, mlvfs_real_root, n) == 0 && (buf[n] == 0 || buf[n] == '/' || mlvfs_real_root[n - 1] == '/');
}

/*
 * 1 if the real folder `dir` is the shoot folder or below it through real folders only: every component
 * after --mlv-dir is lstat'ed (no symlink anywhere) and the realpath must stay inside the shoot.
 */
static int dir_inside_shoot(const char *dir)
{
    size_t n = strlen(mlvfs.mlv_path);
    if (!dir || strncmp(dir, mlvfs.mlv_path, n) != 0 || (dir[n] != 0 && dir[n] != '/' && mlvfs.mlv_path[n - 1] != '/'))
        return 0;
    char *tmp = copy_string(dir);
    if (!tmp) return 0;
    int ok = 1;
    for (char *p = tmp + n; ok && *p; p++)
    {
        if (*p != '/' || p == tmp + n) continue;
        *p = 0;
        struct stat st;
        if (lstat(tmp, &st) != 0 || !S_ISDIR(st.st_mode)) ok = 0;
        *p = '/';
    }
    if (ok && strlen(tmp) > n)
    {
        struct stat st;
        if (lstat(tmp, &st) != 0 || !S_ISDIR(st.st_mode)) ok = 0;
    }
    free(tmp);
    return ok && real_inside_shoot(dir);
}

/* inserts "._" before the last component of a real path (malloc'ed) */
static char *appledouble_of(const char *real)
{
    const char *name = find_last_separator(real) ? find_last_separator(real) + 1 : real;
    size_t dir_len = (size_t)(name - real);
    char *p = malloc(strlen(real) + 3);
    if (!p) return NULL;
    memcpy(p, real, dir_len);
    p[dir_len] = 0;
    strcat(p, "._");
    strcat(p, name);
    return p;
}

/*
 * mlv2dng sidecars (see sidecar.h): a file <clipdir>/<name> of the mount is the real file <MLV folder>/<name>,
 * shown in the clip folder that owns it. Splits the MLV's real path into its folder and clip base name.
 */
static int mlv_dir_and_base(const char *mlv_filename, char **dir, char **base)
{
    *dir = *base = NULL;
    char *sep = find_last_separator(mlv_filename);
    if (!sep) return 0;
    *dir = malloc((size_t)(sep - mlv_filename) + 1);
    if (!*dir) return 0;
    memcpy(*dir, mlv_filename, (size_t)(sep - mlv_filename));
    (*dir)[sep - mlv_filename] = 0;
    *base = copy_string(sep + 1);
    if (!*base) { free(*dir); *dir = NULL; return 0; }
    char *dot = strrchr(*base, '.');
    if (dot) *dot = 0;
    return 1;
}

/* real path of sidecar `name` of clip `mlv_filename`, or NULL if that name is not one of its sidecars */
static char *sidecar_real_path(const char *mlv_filename, const char *name)
{
    if (sidecar_name_hidden(name) || sidecar_name_protected(name) || sidecar_name_virtual(name)) return NULL;
    char *dir = NULL, *base = NULL, *real = NULL;
    if (!mlv_dir_and_base(mlv_filename, &dir, &base)) return NULL;
    struct sidecar_index idx;
    sidecar_index_load(dir, &idx);
    if (sidecar_owned_by(&idx, base, name)) real = path_append(dir, name);
    sidecar_index_free(&idx);
    free(dir);
    free(base);
    return real;
}

/* a name in the Resolve clip folder format resolves to that clip, so a real file of that name is unreachable */
static int name_is_clip_folder_like(const char *name)
{
    char *b = NULL, *e = NULL;
    if (!mlvfs.name_scheme || !resolve_name_match(name, &b, &e)) return 0;
    free(b);
    free(e);
    return 1;
}

/* lists the sidecars of clip `mlv_filename` (regular files of its folder that it owns) */
static void list_sidecars(const char *mlv_filename, void *buf, fuse_fill_dir_t filler)
{
    char *dir = NULL, *base = NULL;
    if (!mlv_dir_and_base(mlv_filename, &dir, &base)) return;
    struct sidecar_index idx;
    sidecar_index_load(dir, &idx);
    DIR *d = opendir(dir);
    if (d)
    {
        struct dirent *child;
        while ((child = readdir(d)) != NULL)
        {
            const char *name = child->d_name;
            if (sidecar_name_hidden(name) || sidecar_name_protected(name) || sidecar_name_virtual(name)) continue;
            if (!sidecar_owned_by(&idx, base, name)) continue;
            int regular = child->d_type == DT_REG;
            if (child->d_type == DT_UNKNOWN)
            {
                char *p = path_append(dir, name);
                struct stat st;
                regular = p && lstat(p, &st) == 0 && S_ISREG(st.st_mode);
                free(p);
            }
            if (regular) filler(buf, name, NULL, 0);
        }
        closedir(d);
    }
    sidecar_index_free(&idx);
    free(dir);
    free(base);
}

/* A path of the mount that may be created/modified: a regular-file name in the source folder tree. */
struct mlvfs_target
{
    char *real;   /* real path on disk */
    char *dir;    /* real folder holding it */
    char *name;   /* its file name (for an AppleDouble "._x": x, the file whose clip owns it) */
    char *clip;   /* clip base when reached through a clip folder, else NULL */
    int appledouble; /* "._x" companion of the writable regular file x: never indexed */
};

static void target_free(struct mlvfs_target *t)
{
    free(t->real);
    free(t->dir);
    free(t->name);
    free(t->clip);
    memset(t, 0, sizeof(*t));
}

/*
 * 0 if `path` may be created, written, renamed or deleted through the mount (it need not exist), else
 * -EACCES: virtual DNG/WAV/GIF/LOG, clip folders, the MLV family (.MLV .M00-.M99), .IDX, .MLD, the
 * sidecar index, .DS_Store, anything below a clip folder's top level. "._x" follows x.
 * The caller still refuses directories and symlinks (see target_is_regular).
 */
static int mlvfs_writable_target(const char *path, struct mlvfs_target *t)
{
    memset(t, 0, sizeof(*t));

    /* name policy (protected/hidden names, ".", "..", .MLD/.IDX components; "._x" follows x): sidecar.c */
    int policy = sidecar_path_check(path);
    if (policy != 0) return policy;

    /* "._x" (extended attributes of x): only for a writable name x (create also wants x to exist) */
    char *subject = appledouble_subject(path);
    if (subject)
    {
        int r = mlvfs_writable_target(subject, t);
        free(subject);
        if (r != 0) return r;
        char *real = appledouble_of(t->real);
        if (!real) { target_free(t); return -ENOMEM; }
        free(t->real);
        t->real = real;
        t->appledouble = 1;
        return 0;
    }

    const char *name = find_last_separator(path) ? find_last_separator(path) + 1 : path;

    char *mlv_filename = NULL;
    char *path_in_mlv = NULL;
    int result = 0;
    if (mlvfs_resolve_path(path, &mlv_filename, &path_in_mlv))
    {
        if (*path_in_mlv == 0 || find_first_separator(path_in_mlv) || sidecar_name_virtual(path_in_mlv)
            || !mlv_dir_and_base(mlv_filename, &t->dir, &t->clip))
        {
            result = -EACCES;
        }
        else
        {
            t->name = copy_string(path_in_mlv);
            t->real = path_append(t->dir, path_in_mlv);
        }
        free(mlv_filename);
        free(path_in_mlv);
    }
    else
    {
        char *rel = path_slashfix(copy_string(path));
        t->real = path_append((const char*)mlvfs.mlv_path, (const char*)rel);
        free(rel);
        t->name = copy_string(name);
        char *sep = t->real ? find_last_separator(t->real) : NULL;
        if (sep)
        {
            t->dir = malloc((size_t)(sep - t->real) + 1);
            if (t->dir)
            {
                memcpy(t->dir, t->real, (size_t)(sep - t->real));
                t->dir[sep - t->real] = 0;
            }
        }
    }
    if (result == 0 && (!t->real || !t->dir || !t->name)) result = -ENOMEM;
    /* never through a symlinked folder, never outside the shoot */
    if (result == 0 && !dir_inside_shoot(t->dir)) result = -EACCES;
    if (result != 0) target_free(t);
    return result;
}

/* an existing target reached through a clip folder must be one of that clip's sidecars */
static int target_owned(const struct mlvfs_target *t)
{
    if (!t->clip || t->appledouble) return 1;
    struct sidecar_index idx;
    sidecar_index_load(t->dir, &idx);
    int owned = sidecar_owned_by(&idx, t->clip, t->name);
    sidecar_index_free(&idx);
    return owned;
}

/* st of an acceptable existing file: regular, not a symlink, single link (a hard link could be an MLV) */
static int regular_single(const struct stat *st)
{
    if (!S_ISREG(st->st_mode)) return -EACCES;
    return st->st_nlink > 1 ? -EACCES : 0;
}

/* 0 if the target exists as a regular single-link file, -ENOENT if missing, -EACCES otherwise */
static int target_is_regular(const struct mlvfs_target *t)
{
    struct stat st;
    if (lstat(t->real, &st) != 0) return -errno;
    return regular_single(&st);
}

/*
 * Allowlist: an existing file may be modified through the mount only if it was created through it (recorded
 * in the index) or its extension is in SIDECAR_MODIFIABLE_EXTS. "._x" follows x.
 */
static int target_modifiable(const struct mlvfs_target *t)
{
    if (sidecar_ext_modifiable(t->name)) return 1;
    struct sidecar_index idx;
    int r = sidecar_index_load(t->dir, &idx);
    int created = r == 0 && sidecar_index_created(&idx, t->name);
    sidecar_index_free(&idx);
    return created;
}

/* everything an existing target must satisfy before it is changed: owned, regular single link, allowlisted */
static int target_check_existing(const struct mlvfs_target *t)
{
    if (!target_owned(t)) return -ENOENT;
    int r = target_is_regular(t);
    if (r != 0) return r;
    return target_modifiable(t) ? 0 : -EACCES;
}

/* index changes for a file that now exists at `t` (created or renamed there through the mount) */
static int target_record(const struct mlvfs_target *t)
{
    if (t->appledouble) return 0;
    struct sidecar_change c = { t->name, SIDECAR_CLEAR, NULL,
                                sidecar_ext_modifiable(t->name) ? SIDECAR_KEEP : SIDECAR_SET };
    if (t->clip && !sidecar_prefix_match(t->clip, t->name))
    {
        c.clip_op = SIDECAR_SET;
        c.clip = t->clip;
    }
    return sidecar_index_apply(t->dir, &c, 1);
}

/* index changes for a file that no longer exists at `t` */
static void target_forget(const struct mlvfs_target *t)
{
    if (t->appledouble) return;
    struct sidecar_change c = { t->name, SIDECAR_CLEAR, NULL, SIDECAR_CLEAR };
    sidecar_index_apply(t->dir, &c, 1);
}

/* opens an existing target for writing: never follows a symlink, refuses anything but a single-link file */
static int open_existing_for_write(const char *real, int flags)
{
    /* O_TRUNC is applied only after the checks, on the descriptor that was checked */
    int fd = open(real, (flags & ~(O_TRUNC | O_CREAT | O_EXCL)) | O_NOFOLLOW | O_NONBLOCK | O_BINARY);
    if (fd < 0) return -errno;
    struct stat st;
    int r = fstat(fd, &st) == 0 ? regular_single(&st) : -errno;
    if (r == 0 && (flags & O_TRUNC) && ftruncate(fd, 0) != 0) r = -errno;
    if (r != 0) { close(fd); return r; }
    return fd;
}

/**
 * try to find the real file path from given virtual path
 * Make sure you free() the result
 * @return NULL if this is a pure virtual file or a char* with the name of the file on disk
 */
static char *mlvfs_resolve_virtual(const char *path)
{
    char *mlv_filename = NULL;
    char *path_in_mlv = NULL;
    char *resolved_filename = NULL;

    /* "._x" lives next to the real file x (sidecars and real files only: never for virtual or MLV entries) */
    char *subject = appledouble_subject(path);
    if (subject)
    {
        char *real = mlvfs_resolve_virtual(subject);
        free(subject);
        if (real && !is_mlv_file(real)) resolved_filename = appledouble_of(real);
        free(real);
        return resolved_filename;
    }
    
    /* is this within a virtual directory? */
    if (mlvfs_resolve_path(path, &mlv_filename, &path_in_mlv))
    {
        int is_in_mlv_root = (find_first_separator(path_in_mlv) == NULL);
        
        if (is_in_mlv_root && !strstr(path,"/._") && (string_ends_with(path_in_mlv, ".dng") || string_ends_with(path_in_mlv, ".wav") || string_ends_with(path_in_mlv, ".gif") || string_ends_with(path_in_mlv, ".log")))
        {
            /* a DNG etc in the MLV root -> virtual */
            resolved_filename = NULL;
        }
        else if (strlen(path_in_mlv) == 0)
        {
            /* it is the MLV itself */
            resolved_filename = copy_string(mlv_filename);
        }
        else if (is_in_mlv_root)
        {
            /* a real file shown in the clip folder: a sidecar, stored next to the MLV (NULL if not this clip's) */
            resolved_filename = sidecar_real_path(mlv_filename, path_in_mlv);
        }
        else
        {
            char *mld_name = copy_string(mlv_filename);
            char *dot = strrchr(mld_name, '.');
            
            if (dot)
            {
                strcpy(dot, ".MLD");
            }
            
            resolved_filename = path_append(mld_name, path_slashfix(path_in_mlv));
            
            free(mld_name);
        }
        free(mlv_filename);
        free(path_in_mlv);
    }
    else
    {
        /* this file is not within a virtual directory, so just get it from the existing one */
        const char *name = find_last_separator(path) ? find_last_separator(path) + 1 : path;
        /* the sidecar index (and its temp files) is never served, whatever the case */
        if (strncasecmp(name, SIDECAR_INDEX_PREFIX, strlen(SIDECAR_INDEX_PREFIX)) != 0)
        {
            char *tmp_path = path_slashfix(copy_string(path));
            resolved_filename = path_append((const char*)mlvfs.mlv_path, (const char*)tmp_path);
            free(tmp_path);
        }
    }

    /* a symlink (or a path through a symlinked folder) is never followed out of the shoot */
    if (resolved_filename && !is_mlv_file(resolved_filename) && !real_inside_shoot(resolved_filename))
    {
        free(resolved_filename);
        resolved_filename = NULL;
    }
    return resolved_filename;
}

static void dng_stamp_mode_generation(struct FUSE_STAT *stbuf);

/**
 * A DNG only exists as `<clip>_NNNNNN.dng` (six digits) for a frame the MLV has, `<clip>` being the
 * folder it is listed in (or that folder's name without its extension). Any other `.dng` name used to
 * get the attributes of frame 0: tools probing a numbered sequence (FFmpeg's image2, so Gyroflow)
 * never found its end and fell back to a single image.
 */
static int is_listed_dng(const char *path, const char *mlv_filename)
{
    const char *sep = find_last_separator(path);
    const char *name = sep ? sep + 1 : path;
    size_t len = strlen(name);
    if (len < 12 || strcmp(name + len - 4, ".dng") != 0 || name[len - 11] != '_') return 0;
    for (size_t i = len - 10; i < len - 4; i++)
    {
        if (name[i] < '0' || name[i] > '9') return 0;
    }
    if (!sep) return 0;
    const char *parent = sep;
    while (parent > path && parent[-1] != '/' && parent[-1] != '\\') parent--;
    size_t parent_len = (size_t)(sep - parent);
    size_t prefix_len = len - 11;
    int same = parent_len == prefix_len && strncmp(parent, name, prefix_len) == 0;
    if (!same)
    {
        const char *dot = NULL;
        for (const char *c = parent; c < sep; c++) if (*c == '.') dot = c;
        same = dot && (size_t)(dot - parent) == prefix_len && strncmp(parent, name, prefix_len) == 0;
    }
    if (!same) return 0;
    return atoi(name + len - 10) < mlv_get_frame_count(mlv_filename);
}

static int mlvfs_getattr(const char *path, struct FUSE_STAT *stbuf)
{
    memset(stbuf, 0, sizeof(struct FUSE_STAT));

    int result = -ENOENT;
    char *mlv_filename = NULL;
    char *path_in_mlv = NULL;
    char *resolved_filename = NULL;

    /* try to find the real file on disk */
    resolved_filename = mlvfs_resolve_virtual(path);

    if (resolved_filename)
    {
        /* now try to get the file stat */
        struct STAT64 file_stat;
        int stat_code = STAT64(resolved_filename, &file_stat);

        /* if that is a MLV file, fake it to be a directory */
        if (is_mlv_file(resolved_filename))
        {
            stbuf->st_mode = S_IFDIR | 0777;
            stbuf->st_nlink = 3;

#ifdef WIN32
            stbuf->st_atim = timeToTimestruct(file_stat.st_atime);
            stbuf->st_ctim = timeToTimestruct(file_stat.st_ctime);
            stbuf->st_mtim = timeToTimestruct(file_stat.st_mtime);
#elif __DARWIN_UNIX03
            memcpy(&stbuf->st_atimespec, &file_stat.st_atimespec, sizeof(struct timespec));
            memcpy(&stbuf->st_birthtimespec, &file_stat.st_birthtimespec, sizeof(struct timespec));
            memcpy(&stbuf->st_ctimespec, &file_stat.st_ctimespec, sizeof(struct timespec));
            memcpy(&stbuf->st_mtimespec, &file_stat.st_mtimespec, sizeof(struct timespec));
            /* the clip folder changes whenever a sidecar is created, renamed or deleted next to the MLV: take
               the source folder's mtime/ctime when newer, so the NFS client drops its cached listing (else it
               keeps answering "no such file" for new entries, e.g. the "._x" attribute files) */
            char *src_dir = NULL, *clip_base = NULL;
            struct STAT64 dir_stat;
            if (mlv_dir_and_base(resolved_filename, &src_dir, &clip_base) && STAT64(src_dir, &dir_stat) == 0)
            {
                struct timespec *dir_times[] = { &dir_stat.st_mtimespec, &dir_stat.st_ctimespec };
                struct timespec *clip_times[] = { &stbuf->st_mtimespec, &stbuf->st_ctimespec };
                for (int i = 0; i < 2; i++)
                {
                    if (dir_times[i]->tv_sec > clip_times[i]->tv_sec
                        || (dir_times[i]->tv_sec == clip_times[i]->tv_sec && dir_times[i]->tv_nsec > clip_times[i]->tv_nsec))
                        *clip_times[i] = *dir_times[i];
                }
            }
            free(src_dir);
            free(clip_base);
#else
            memcpy(&stbuf->st_atim, &file_stat.st_atim, sizeof(struct timespec));
            memcpy(&stbuf->st_ctim, &file_stat.st_ctim, sizeof(struct timespec));
            memcpy(&stbuf->st_mtim, &file_stat.st_mtim, sizeof(struct timespec));
#endif
        }
        else if (stat_code == 0)
        {
            stbuf->st_uid = file_stat.st_uid;
            stbuf->st_gid = file_stat.st_gid;
            stbuf->st_mode = file_stat.st_mode;
            stbuf->st_size = file_stat.st_size;
            stbuf->st_nlink = file_stat.st_nlink;
            stbuf->st_rdev = file_stat.st_rdev;
            stbuf->st_dev = file_stat.st_dev;
            stbuf->st_ino = file_stat.st_ino;
#if defined(__DARWIN_UNIX03)
            memcpy(&stbuf->st_atimespec, &file_stat.st_atimespec, sizeof(struct timespec));
            memcpy(&stbuf->st_birthtimespec, &file_stat.st_birthtimespec, sizeof(struct timespec));
            memcpy(&stbuf->st_ctimespec, &file_stat.st_ctimespec, sizeof(struct timespec));
            memcpy(&stbuf->st_mtimespec, &file_stat.st_mtimespec, sizeof(struct timespec));
#elif defined(_WIN32)
            stbuf->st_atim = timeToTimestruct(file_stat.st_atime);
            stbuf->st_ctim = timeToTimestruct(file_stat.st_ctime);
            stbuf->st_mtim = timeToTimestruct(file_stat.st_mtime);
#else
            stbuf->st_atim = file_stat.st_atim;
            stbuf->st_ctim = file_stat.st_ctim;
            stbuf->st_mtim = file_stat.st_mtim;
#endif
        }
        free(resolved_filename);

        return (stat_code == 0) ? 0 : -ENOENT;
    }

    /* so this must be a virtual file, fetch MLV name and path */
    if (mlvfs_resolve_path(path, &mlv_filename, &path_in_mlv))
    {
        if (string_ends_with(path_in_mlv, ".dng") && !is_listed_dng(path, mlv_filename))
        {
            /* not a frame of this clip: -ENOENT */
        }
        else if (string_ends_with(path_in_mlv, ".dng") || string_ends_with(path_in_mlv, ".wav") || string_ends_with(path_in_mlv, ".gif") || string_ends_with(path_in_mlv, ".log"))
        {
            /* if it's a file in root, all accesses to DNG, WAV, GIF and LOG are redirected */
            struct FUSE_STAT * dng_st = NULL;

            if (string_ends_with(path_in_mlv, ".dng") && (dng_st = lookup_dng_attr(mlv_filename)) != NULL)
            {
                memcpy(stbuf, dng_st, sizeof(struct FUSE_STAT));
                result = 0;
            }
            else
            {
                int frame_number = string_ends_with(path_in_mlv, ".dng") ? get_mlv_frame_number(path_in_mlv) : 0;

                /* virtual files are never writable (the mount is no longer "-o ro": writes go to sidecars) */
                stbuf->st_mode = S_IFREG | 0444;
                stbuf->st_nlink = 1;

                struct frame_headers frame_headers;
                if (mlv_get_frame_headers(mlv_filename, frame_number, &frame_headers))
                {
                    struct tm tm_str;
                    tm_str.tm_sec = (int)(frame_headers.rtci_hdr.tm_sec + (frame_headers.vidf_hdr.timestamp - frame_headers.rtci_hdr.timestamp) / 1000000);
                    tm_str.tm_min = frame_headers.rtci_hdr.tm_min;
                    tm_str.tm_hour = frame_headers.rtci_hdr.tm_hour;
                    tm_str.tm_mday = frame_headers.rtci_hdr.tm_mday;
                    tm_str.tm_mon = frame_headers.rtci_hdr.tm_mon;
                    tm_str.tm_year = frame_headers.rtci_hdr.tm_year;
                    tm_str.tm_isdst = frame_headers.rtci_hdr.tm_isdst;

                    struct timespec timespec_str;
                    timespec_str.tv_sec = mktime(&tm_str);
                    timespec_str.tv_nsec = ((frame_headers.vidf_hdr.timestamp - frame_headers.rtci_hdr.timestamp) % 1000000) * 1000;

                    // OS-specific timestamps
#if __DARWIN_UNIX03
                    memcpy(&stbuf->st_atimespec, &timespec_str, sizeof(struct timespec));
                    memcpy(&stbuf->st_birthtimespec, &timespec_str, sizeof(struct timespec));
                    memcpy(&stbuf->st_ctimespec, &timespec_str, sizeof(struct timespec));
                    memcpy(&stbuf->st_mtimespec, &timespec_str, sizeof(struct timespec));
#else
                    memcpy(&stbuf->st_atim, &timespec_str, sizeof(struct timespec));
                    memcpy(&stbuf->st_ctim, &timespec_str, sizeof(struct timespec));
                    memcpy(&stbuf->st_mtim, &timespec_str, sizeof(struct timespec));
#endif

                    if (string_ends_with(path_in_mlv, ".dng"))
                    {
                        stbuf->st_size = dng_get_size(&frame_headers);
                        register_dng_attr(mlv_filename, stbuf);
                    }
                    else if (string_ends_with(path_in_mlv, ".gif"))
                    {
                        stbuf->st_size = gif_get_size(&frame_headers);
                    }
                    else if (string_ends_with(path_in_mlv, ".log"))
                    {
                        char * log = mlv_read_debug_log(mlv_filename);
                        if (log)
                        {
                            stbuf->st_size = strlen(log);
                            free(log);
                        }
                    }
                    else
                    {
                        stbuf->st_size = wav_get_size(mlv_filename);
                    }
                    result = 0; // DNG frame found
                }
            }

            if (result == 0 && string_ends_with(path_in_mlv, ".dng"))
            {
                dng_stamp_mode_generation(stbuf);
            }
        }
        free(mlv_filename);
        free(path_in_mlv);
    }

    return result;
}

/*
 * Live dual ISO switch: the FUSE-T NFS client caches file pages and only drops them when the
 * file's change/modify time changes. Shift the DNG times by the mode generation (in microseconds,
 * zero until the first switch) so a frame read before a switch is fetched again afterwards.
 */
static void dng_stamp_mode_generation(struct FUSE_STAT *stbuf)
{
    unsigned generation = dual_iso_generation();
    if (generation == 0) return;
    long offset_ns = (long)(generation % 1000000) * 1000;
#if __DARWIN_UNIX03
    struct timespec *times[] = { &stbuf->st_mtimespec, &stbuf->st_ctimespec };
#else
    struct timespec *times[] = { &stbuf->st_mtim, &stbuf->st_ctim };
#endif
    for (int i = 0; i < 2; i++)
    {
        times[i]->tv_nsec += offset_ns;
        while (times[i]->tv_nsec >= 1000000000L)
        {
            times[i]->tv_nsec -= 1000000000L;
            times[i]->tv_sec++;
        }
    }
}

static int mlvfs_open(const char *path, struct fuse_file_info *fi)
{
    int result = 0;

    /* reset the cached image buffer, if any */
    fi->fh = 0;

    /* write access: only sidecars / real files of the source folder, never virtual or MLV files */
    if ((fi->flags & O_ACCMODE) != O_RDONLY || (fi->flags & O_TRUNC))
    {
        struct mlvfs_target t;
        int r = mlvfs_writable_target(path, &t);
        if (r == 0) r = target_check_existing(&t);
        if (r == 0)
        {
            int fd = open_existing_for_write(t.real, fi->flags & (O_ACCMODE | O_TRUNC | O_APPEND));
            if (fd < 0) r = fd;
            else close(fd);
        }
        target_free(&t);
        return r;
    }

    /* try to find the real file on disk */
    char *resolved_filename = mlvfs_resolve_virtual(path);

    if (resolved_filename)
    {
        int fd = open(resolved_filename, O_RDONLY | O_BINARY);
        free(resolved_filename);

        if (fd < 0)
        {
            return -errno;
        }

        /* always close file after read/write operations. else deleting etc will fail on windows */
        close(fd);

        return 0;
    }

    /* virtual DNG: the handle holds one reference on its image buffer until release (decoded at the
       first read). It keeps serving that buffer even across a dual ISO switch, so one file never
       mixes two modes, and it can never be freed under the handle. */
    if (string_ends_with(path, ".dng"))
    {
        char *mlv_filename = NULL;
        char *path_in_mlv = NULL;
        if (mlvfs_resolve_path(path, &mlv_filename, &path_in_mlv) && string_ends_with(path_in_mlv, ".dng"))
        {
            int was_created = 0;
            fi->fh = (uint64_t)get_or_create_image_buffer(path, NULL, &was_created);
        }
        free(mlv_filename);
        free(path_in_mlv);
    }

    return result;
}

static int mlvfs_readdir(const char *path, void *buf, fuse_fill_dir_t filler, FUSE_OFF_T offset, struct fuse_file_info *fi)
{
    char *real_path = NULL;
    char *mlv_filename = NULL;
    char *path_in_mlv = NULL;
    int result = -ENOENT;
    int is_mld_dir = 0;

    if (string_ends_with(path, ".MLD"))
    {
        return -ENOENT;
    }

    /* first check if that directory can be resolved */
    if (mlvfs_resolve_path(path, &mlv_filename, &path_in_mlv))
    {
        /* it refers to a subdir (existing or not) */
        if (strlen(path_in_mlv) > 0)
        {
            real_path = mlvfs_resolve_virtual(path);
        }
        else
        {
            /* it refers to the MLV itself */
            filler(buf, ".", NULL, 0);
            filler(buf, "..", NULL, 0);
            is_mld_dir = 1;

            char * mlv_basename = NULL;
            if(get_mlv_basename(mlv_filename, &mlv_basename))
            {
                char *filename = malloc(sizeof(char) * (strlen(mlv_basename) + 1024));
                if (filename)
                {
                    if (has_audio(mlv_filename))
                    {
                        sprintf(filename, "%s.wav", mlv_basename);
                        filler(buf, filename, NULL, 0);
                    }
                    sprintf(filename, "%s.log", mlv_basename);
                    filler(buf, filename, NULL, 0);
                    int frame_count = mlv_get_frame_count(mlv_filename);
                    for (int i = 0; i < frame_count; i++)
                    {
                        sprintf(filename, "%s_%06d.dng", mlv_basename, i);
                        filler(buf, filename, NULL, 0);
                    }
                    sprintf(filename, "_PREVIEW.gif");
                    filler(buf, filename, NULL, 0);
                    result = 0;

                    /* real files saved next to the MLV that belong to this clip (sidecar.h) */
                    list_sidecars(mlv_filename, buf, filler);

                    free(filename);
                }
                else
                {
                    int err = errno;
                    err_printf("malloc error: %s\n", strerror(err));
                    result = -ENOENT;
                }
                free(mlv_basename);
            }
            else
            {
                err_printf("could not get mlv basename\n");
            }
        }
        free(mlv_filename);
        free(path_in_mlv);
    }
    else
    {
        /* its not within a MLV */
        char *tmp_path = path_slashfix(copy_string(path));
        real_path = path_append((const char*)mlvfs.mlv_path, (const char*)tmp_path);
        free(tmp_path);
        if (real_path && !real_inside_shoot(real_path)) /* never list a folder outside the shoot */
        {
            free(real_path);
            real_path = NULL;
        }
    }

    if (real_path)
    {
        DIR * dir = opendir(real_path);

        if (dir != NULL)
        {
            if (!is_mld_dir)
            {
                filler(buf, ".", NULL, 0);
                filler(buf, "..", NULL, 0);
            }
            struct dirent * child;

            while ((child = readdir(dir)) != NULL)
            {
                /* ignore MLD directories and ./.. as we already put them */
                if (string_ends_with(child->d_name, ".MLD") || string_ends_with(child->d_name, ".IDX") || !strcmp(child->d_name, "..") || !strcmp(child->d_name, "."))
                {
                    continue;
                }

                char * real_file_path = path_append(real_path, child->d_name);
                char * mlv_basename = NULL;

                if (mlvfs.name_scheme && get_mlv_basename(real_file_path, &mlv_basename))
                {
                    filler(buf, mlv_basename, NULL, 0);
                    free(mlv_basename);
                }
                else if (string_ends_with(child->d_name, ".MLV") || string_ends_with(child->d_name, ".mlv") || child->d_type == DT_DIR || is_mld_dir)
                {
                    filler(buf, child->d_name, NULL, 0);
                }
                else
                {
                    /* other real files are mirrored (sidecars too), except protected/hidden names and names
                       that would resolve to a clip folder */
                    int is_dir = 0, is_reg = child->d_type == DT_REG;
                    if (child->d_type == DT_UNKNOWN) // If d_type is not supported on this filesystem
                    {
                        struct stat file_stat;
                        if (lstat(real_file_path, &file_stat) == 0)
                        {
                            is_dir = S_ISDIR(file_stat.st_mode);
                            is_reg = S_ISREG(file_stat.st_mode);
                        }
                    }
                    if (is_dir
                        || (is_reg && !sidecar_name_hidden(child->d_name) && !sidecar_name_protected(child->d_name)
                            && !name_is_clip_folder_like(child->d_name)))
                    {
                        filler(buf, child->d_name, NULL, 0);
                    }
                }
                free(real_file_path);
            }
            closedir(dir);
            result = 0;
        }
        free(real_path);
    }

    return result;
}

static int mlvfs_read(const char *path, char *buf, size_t size, FUSE_OFF_T offset, struct fuse_file_info *fi)
{
    /* if we already had a read on that handle and it was a .dng, it's info will be cached */
    if (fi->fh == 0)
    {
        /* files are always opened/closed before/after any file operation */
        char *resolved_filename = mlvfs_resolve_virtual(path);
        int fd = -1;

        if (resolved_filename)
        {
            fd = open(resolved_filename, O_RDONLY | O_BINARY);
            free(resolved_filename);

            if (fd < 0)
            {
                return -errno;
            }

            int res = (int)pread(fd, buf, size, offset);
            if (res < 0)
            {
                res = -errno;
            }

            /* always close file after read/write operations. else deleting etc will fail on windows */
            close(fd);

            return res;
        }
    }

    char *mlv_filename = NULL;
    char *path_in_mlv = NULL;

    /* if there is no handle, it must be a virtual file, or it is an already opened .dng */
    if (fi->fh || mlvfs_resolve_path(path, &mlv_filename, &path_in_mlv))
    {
        if (fi->fh || string_ends_with(path_in_mlv, ".dng"))
        {
            size_t header_size = dng_get_header_size();
            size_t remaining = 0;
            off_t image_offset = 0;
            int was_created = 0;

            /* the handle's buffer (referenced at open), else a reference for this read only */
            struct image_buffer * image_buffer = (struct image_buffer *)fi->fh;
            struct image_buffer * temporary = NULL;
            
            if (image_buffer)
            {
                lock_image_buffer_data(image_buffer, &process_frame);
            }
            else
            {
                image_buffer = temporary = get_or_create_image_buffer(path, NULL, &was_created);
                if (image_buffer) lock_image_buffer_data(image_buffer, &process_frame);
            }

            if (!image_buffer)
            {
                err_printf("DNG image_buffer is NULL\n");
                free(mlv_filename);
                free(path_in_mlv);
                return -EIO;
            }
            if (!image_buffer->header || !image_buffer->data)
            {
                err_printf("DNG image_buffer->%s is NULL\n", image_buffer->header ? "data" : "header");
                unlock_image_buffer_data(image_buffer);
                release_image_buffer(temporary);
                free(mlv_filename);
                free(path_in_mlv);
                return -EIO;
            }

            /* sanitize parameters to prevent errors by accesses beyond end */
            long file_size = image_buffer->header_size + image_buffer->size;
            long read_offset = MAX(0, MIN(offset, file_size));
            long read_size = MAX(0, MIN(size, file_size - read_offset));

            if (read_offset + read_size > file_size)
            {
                read_size = (size_t)(file_size - read_offset);
            }

            if (read_offset < header_size && image_buffer->header_size > 0)
            {
                remaining = MIN(read_size, header_size - read_offset);
                memcpy(buf, image_buffer->header + read_offset, remaining);
            }
            else
            {
                image_offset = read_offset - header_size;
            }

            if (remaining < read_size && image_buffer->size > 0)
            {
                uint8_t* image_output_buf = (uint8_t*)buf + remaining;
                memcpy(image_output_buf, ((uint8_t*)image_buffer->data) + image_offset, MIN(read_size - remaining, image_buffer->size - image_offset));
            }
            
            unlock_image_buffer_data(image_buffer);
            release_image_buffer(temporary);
            free(mlv_filename);
            free(path_in_mlv);
            return (int)read_size;
        }
        else if (string_ends_with(path_in_mlv, ".wav"))
        {
            int result = (int)wav_get_data(mlv_filename, (uint8_t*)buf, offset, size);
            free(mlv_filename);
            free(path_in_mlv);
            return result;
        }
        else if (string_ends_with(path_in_mlv, ".gif"))
        {
            int was_created;
            struct image_buffer * image_buffer = get_or_create_image_buffer(path, NULL, &was_created);
            if (!image_buffer)
            {
                err_printf("GIF image_buffer is NULL\n");
                free(mlv_filename);
                free(path_in_mlv);
                return 0;
            }
            lock_image_buffer_data(image_buffer, &create_preview);
            if (!image_buffer->data)
            {
                err_printf("GIF image_buffer->data is NULL\n");
                unlock_image_buffer_data(image_buffer);
                release_image_buffer(image_buffer);
                free(mlv_filename);
                free(path_in_mlv);
                return 0;
            }

            /* ensure that reads with offset beyond end will not cause negative memcpy sizes */
            long read_offset = MAX(0, MIN(offset, image_buffer->size));
            long read_size = MAX(0, MIN(size, image_buffer->size - read_offset));

            memcpy(buf, ((uint8_t*)image_buffer->data) + read_offset, read_size);
            unlock_image_buffer_data(image_buffer);
            release_image_buffer(image_buffer);
            free(mlv_filename);
            free(path_in_mlv);
            return (int)read_size;
        }
        else if (string_ends_with(path_in_mlv, ".log"))
        {
            char * log = mlv_read_debug_log(mlv_filename);
            size_t read_bytes = 0;

            if (log)
            {
                if (offset < strlen(log))
                {
                    read_bytes = MIN(size, strlen(log) - offset);
                    memcpy(buf, log + offset, read_bytes);
                }
                free(log);
            }
            free(mlv_filename);
            free(path_in_mlv);
            return (int)read_bytes;
        }
        free(mlv_filename);
        free(path_in_mlv);
    }
    
    return -ENOENT;
}

/*
 * mlv2dng: the mount is writable for sidecars only (sidecar.h). Through the mount root or a clip folder:
 *  - a NEW file of any non-protected name may be created (stored next to the MLV / in the source folder);
 *  - an EXISTING file may be written, truncated, renamed, deleted only if it is a regular single-link file
 *    (never a symlink, never a hard link: it could be an MLV), owned by the clip folder addressed, and either
 *    created through the mount (index) or of an allowlisted extension (SIDECAR_MODIFIABLE_EXTS);
 *  - protected names (MLV family, .IDX, .MLD, index, .DS_Store), virtual files, clip folders and anything
 *    through a symlinked folder or outside the shoot are refused with EACCES; mkdir/rmdir return EROFS.
 * Writes are plain POSIX calls on the real file, opened (O_NOFOLLOW, then fstat-checked) and closed per call.
 */
static int mlvfs_create(const char *path, mode_t mode, struct fuse_file_info *fi)
{
    fi->fh = 0;
    struct mlvfs_target t;
    int r = mlvfs_writable_target(path, &t);
    if (r != 0) return r;
    struct stat st;
    if (t.appledouble)
    {
        /* extended attributes only for an existing regular single-link file that may be modified */
        char *subject = copy_string(t.real);
        char *name = subject ? find_last_separator(subject) : NULL;
        if (name) memmove(name + 1, name + 3, strlen(name + 3) + 1);
        if (!subject || !name || lstat(subject, &st) != 0 || regular_single(&st) != 0 || !target_modifiable(&t))
            r = -EACCES;
        free(subject);
    }
    if (r == 0 && lstat(t.real, &st) == 0)
    {
        /* create over an existing file = modify it */
        if (fi->flags & O_EXCL) r = -EEXIST;
        else r = target_check_existing(&t);
        if (r == 0)
        {
            int fd = open_existing_for_write(t.real, O_WRONLY | (fi->flags & O_TRUNC));
            if (fd < 0) r = fd;
            else close(fd);
        }
    }
    else if (r == 0)
    {
        /* a new file: make sure its index entry can be written before creating it */
        int needs_index = !t.appledouble && (!sidecar_ext_modifiable(t.name)
                                             || (t.clip && !sidecar_prefix_match(t.clip, t.name)));
        if (needs_index) r = sidecar_index_writable(t.dir);
        if (r == 0)
        {
            int fd = open(t.real, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_BINARY, (mode & 0777) ? (mode & 0777) : 0644);
            if (fd < 0) r = -errno;
            else
            {
                close(fd);
                r = target_record(&t);
                if (r != 0) unlink(t.real); /* not recorded: do not leave an untracked file behind */
            }
        }
    }
    target_free(&t);
    return r;
}

static int mlvfs_fsync(const char *path, int isdatasync, struct fuse_file_info *fi)
{
    /* we always close files on every read/write, no need to fsync */
    return 0;
}

static int mlvfs_mkdir(const char *path, mode_t mode)
{
    return -EROFS;
}

static int mlvfs_release(const char *path, struct fuse_file_info *fi)
{
    /* drop this handle's reference only: other handles of the same path keep theirs */
    release_image_buffer((struct image_buffer *)fi->fh);
    fi->fh = 0;
    return 0;
}

static int mlvfs_rename(const char *from, const char *to)
{
    struct mlvfs_target f, t;
    int r = mlvfs_writable_target(from, &f);
    if (r != 0) return r;
    r = mlvfs_writable_target(to, &t);
    if (r != 0) { target_free(&f); return r; }
    if (f.appledouble != t.appledouble) r = -EACCES; /* "._x" only renames to another "._y" */
    if (r == 0) r = target_check_existing(&f);
    struct stat st;
    if (r == 0 && lstat(t.real, &st) == 0) r = target_check_existing(&t); /* replacing = modifying */
    if (r == 0 && !f.appledouble)
    {
        r = sidecar_index_writable(f.dir);
        if (r == 0) r = sidecar_index_writable(t.dir);
    }
    if (r == 0 && rename(f.real, t.real) != 0) r = -errno;
    if (r == 0 && !f.appledouble)
    {
        /* carry the "._x" attribute file along ourselves: the NFS client does not always do it */
        char *fad = appledouble_of(f.real), *tad = appledouble_of(t.real);
        if (fad && tad && lstat(fad, &st) == 0 && regular_single(&st) == 0
            && (lstat(tad, &st) != 0 || regular_single(&st) == 0))
            rename(fad, tad);
        free(fad);
        free(tad);
        target_forget(&f);
        r = target_record(&t);
    }
    target_free(&f);
    target_free(&t);
    return r;
}

static int mlvfs_rmdir(const char *path)
{
    return -EROFS;
}

static int mlvfs_unlink(const char *path)
{
    struct mlvfs_target t;
    int r = mlvfs_writable_target(path, &t);
    if (r != 0) return r;
    r = target_check_existing(&t);
    if (r == 0 && unlink(t.real) != 0) r = -errno;
    if (r == 0 && !t.appledouble)
    {
        /* never leave an orphan "._x" attribute file next to the rushes */
        char *ad = appledouble_of(t.real);
        struct stat st;
        if (ad && lstat(ad, &st) == 0 && regular_single(&st) == 0) unlink(ad);
        free(ad);
        target_forget(&t);
    }
    target_free(&t);
    return r;
}

static int mlvfs_truncate(const char *path, FUSE_OFF_T offset)
{
    struct mlvfs_target t;
    int r = mlvfs_writable_target(path, &t);
    if (r != 0) return r;
    r = target_check_existing(&t);
    if (r == 0)
    {
        int fd = open_existing_for_write(t.real, O_WRONLY);
        if (fd < 0) r = fd;
        else
        {
            if (ftruncate(fd, offset) != 0) r = -errno;
            close(fd);
        }
    }
    target_free(&t);
    return r;
}

static int mlvfs_ftruncate(const char *path, FUSE_OFF_T offset, struct fuse_file_info *fi)
{
    return mlvfs_truncate(path, offset);
}

static int mlvfs_write(const char *path, const char *buf, size_t size, FUSE_OFF_T offset, struct fuse_file_info *fi)
{
    struct mlvfs_target t;
    int r = mlvfs_writable_target(path, &t);
    if (r != 0) return r;
    if (!target_owned(&t)) r = -ENOENT;
    else if (!target_modifiable(&t)) r = -EACCES;
    if (r == 0)
    {
        int fd = open_existing_for_write(t.real, O_WRONLY); /* fstat-checked: regular, single link */
        if (fd < 0) r = fd;
        else
        {
            ssize_t w = pwrite(fd, buf, size, offset);
            r = w < 0 ? -errno : (int)w;
            close(fd);
        }
    }
    target_free(&t);
    return r;
}

static int mlvfs_utimens(const char *path, const struct timespec tv[2])
{
    struct mlvfs_target t;
    int r = mlvfs_writable_target(path, &t);
    if (r != 0) return r;
    r = target_check_existing(&t);
    if (r == 0 && utimensat(AT_FDCWD, t.real, tv, AT_SYMLINK_NOFOLLOW) != 0) r = -errno;
    target_free(&t);
    return r;
}

/* permissions and owners of sidecars are left as created: accepted as no-ops so copies don't fail */
static int mlvfs_chmod(const char *path, mode_t mode)
{
    struct mlvfs_target t;
    int r = mlvfs_writable_target(path, &t);
    if (r != 0) return r;
    r = target_check_existing(&t);
    target_free(&t);
    return r;
}

static int mlvfs_chown(const char *path, uid_t uid, gid_t gid)
{
    return mlvfs_chmod(path, 0);
}

static int mlvfs_statfs(const char *path, struct statvfs *stat)
{
    /* sidecars are written to the source folder: report its real capacity and free space */
    if (statvfs(mlvfs.mlv_path, stat) == 0) return 0;
    stat->f_bsize = 512;
    stat->f_blocks = (1 * 1024 * 1024 * 1024) / stat->f_bsize;
    stat->f_bfree = stat->f_blocks;
    stat->f_bavail = stat->f_blocks;

    return 0;
}

static int mlvfs_wrap_getattr(const char *path, struct FUSE_STAT *stbuf)
{
    dbg_printf("'%s' 0x%08X\n", path, (uint32_t)stbuf);
    TRY_WRAP(return mlvfs_getattr(path, stbuf); )
}
static int mlvfs_wrap_open(const char *path, struct fuse_file_info *fi)
{
    dbg_printf("'%s' 0x%08X\n", path, (uint32_t)fi);
    TRY_WRAP(return mlvfs_open(path, fi); )
}
static int mlvfs_wrap_readdir(const char *path, void *buf, fuse_fill_dir_t filler, FUSE_OFF_T offset, struct fuse_file_info *fi)
{
    dbg_printf("'%s' 0x%08X 0x%08X 0x%08X 0x%08X\n", path, (uint32_t)buf, (uint32_t)filler, (uint32_t)offset, (uint32_t)fi);
    TRY_WRAP(return mlvfs_readdir(path, buf, filler, offset, fi); )
}
static int mlvfs_wrap_read(const char *path, char *buf, size_t size, FUSE_OFF_T offset, struct fuse_file_info *fi)
{
    dbg_printf("'%s' 0x%08X 0x%08X 0x%08X 0x%08X\n", path, (uint32_t)buf, (uint32_t)size, (uint32_t)offset, (uint32_t)fi);
    TRY_WRAP(return mlvfs_read(path, buf, size, offset, fi); )
}
static int mlvfs_wrap_create(const char *path, mode_t mode, struct fuse_file_info *fi)
{
    dbg_printf("'%s' 0x%08X 0x%08X\n", path, (uint32_t)mode, (uint32_t)fi);
    TRY_WRAP(return mlvfs_create(path, mode, fi); )
}
static int mlvfs_wrap_fsync(const char *path, int isdatasync, struct fuse_file_info *fi)
{
    dbg_printf("'%s' 0x%08X 0x%08X\n", path, (uint32_t)isdatasync, (uint32_t)fi);
    TRY_WRAP(return mlvfs_fsync(path, isdatasync, fi); )
}
static int mlvfs_wrap_mkdir(const char *path, mode_t mode)
{
    dbg_printf("'%s' 0x%08X\n", path, (uint32_t)mode);
    TRY_WRAP(return mlvfs_mkdir(path, mode); )
}
static int mlvfs_wrap_release(const char *path, struct fuse_file_info *fi)
{
    dbg_printf("'%s' 0x%08X\n", path, (uint32_t)fi);
    TRY_WRAP(return mlvfs_release(path, fi); )
}
static int mlvfs_wrap_rename(const char *from, const char *to)
{
    dbg_printf("'%s' '%s'\n", from, to);
    TRY_WRAP(return mlvfs_rename(from, to); )
}
static int mlvfs_wrap_rmdir(const char *path)
{
    dbg_printf("'%s'\n", path);
    TRY_WRAP(return mlvfs_rmdir(path); )
}
static int mlvfs_wrap_truncate(const char *path, FUSE_OFF_T offset)
{
    dbg_printf("'%s' 0x%08X\n", path, (uint32_t)offset);
    TRY_WRAP(return mlvfs_truncate(path, offset); )
}
static int mlvfs_wrap_write(const char *path, const char *buf, size_t size, FUSE_OFF_T offset, struct fuse_file_info *fi)
{
    dbg_printf("'%s' 0x%08X 0x%08X 0x%08X 0x%08X\n", path, (uint32_t)buf, (uint32_t)size, (uint32_t)offset, (uint32_t)fi);
    TRY_WRAP(return mlvfs_write(path, buf, size, offset, fi); )
}
static int mlvfs_wrap_statfs(const char *path, struct statvfs *stat)
{
    dbg_printf("'%s' 0x%08X\n", path, (uint32_t)stat);
    TRY_WRAP(return mlvfs_statfs(path, stat); )
}
static int mlvfs_wrap_unlink(const char *path)
{
    dbg_printf("'%s'\n", path);
    TRY_WRAP(return mlvfs_unlink(path); )
}
static int mlvfs_wrap_ftruncate(const char *path, FUSE_OFF_T offset, struct fuse_file_info *fi)
{
    dbg_printf("'%s' 0x%08X\n", path, (uint32_t)offset);
    TRY_WRAP(return mlvfs_ftruncate(path, offset, fi); )
}
static int mlvfs_wrap_utimens(const char *path, const struct timespec tv[2])
{
    dbg_printf("'%s'\n", path);
    TRY_WRAP(return mlvfs_utimens(path, tv); )
}
static int mlvfs_wrap_chmod(const char *path, mode_t mode)
{
    dbg_printf("'%s' 0x%08X\n", path, (uint32_t)mode);
    TRY_WRAP(return mlvfs_chmod(path, mode); )
}
static int mlvfs_wrap_chown(const char *path, uid_t uid, gid_t gid)
{
    dbg_printf("'%s'\n", path);
    TRY_WRAP(return mlvfs_chown(path, uid, gid); )
}

/* runs after FUSE has daemonized (if it does), so the watcher thread survives the fork */
static void *mlvfs_init(struct fuse_conn_info *conn)
{
    (void)conn;
    dual_iso_start_watcher();
    return NULL;
}

static struct fuse_operations mlvfs_filesystem_operations =
{
    .getattr     = mlvfs_wrap_getattr,
    .open        = mlvfs_wrap_open,
    .read        = mlvfs_wrap_read,
    .readdir     = mlvfs_wrap_readdir,
    .create      = mlvfs_wrap_create,
    .fsync       = mlvfs_wrap_fsync,
    .mkdir       = mlvfs_wrap_mkdir,
    .release     = mlvfs_wrap_release,
    .rename      = mlvfs_wrap_rename,
    .rmdir       = mlvfs_wrap_rmdir,
    .truncate    = mlvfs_wrap_truncate,
    .write       = mlvfs_wrap_write,
    .statfs      = mlvfs_wrap_statfs,
    .unlink      = mlvfs_wrap_unlink,
    .ftruncate   = mlvfs_wrap_ftruncate,
    .utimens     = mlvfs_wrap_utimens,
    .chmod       = mlvfs_wrap_chmod,
    .chown       = mlvfs_wrap_chown,
    .init        = mlvfs_init
};

struct fuse_opt_ex
{
    struct fuse_opt opt;            /* Fuse-compatible option */
    const char * help;              /* Help text for each option */
    const char * next_group;        /* Option group name for the next options (fixme: a little hackish) */
};

#define MLVFS_OPTION(option, field, value, help, next_group) \
    { { option, offsetof(struct mlvfs, field), value }, help, next_group }

static const struct fuse_opt_ex mlvfs_opts_ex[] =
{
    MLVFS_OPTION("--mlv_dir=%s",        mlv_path,                 0, 0,
"File/folder options"),
    MLVFS_OPTION("--mlv-dir=%s",        mlv_path,                 0, "Directory containing MLV files", 0),
    MLVFS_OPTION("--resolve-naming",    name_scheme,              1, "DNG file names compatible with DaVinci Resolve",
"Processing options"),
    MLVFS_OPTION("--cs2x2",             chroma_smooth,            2, "2x2 chroma smoothing", 0),
    MLVFS_OPTION("--cs3x3",             chroma_smooth,            3, "3x3 chroma smoothing", 0),
    MLVFS_OPTION("--cs5x5",             chroma_smooth,            5, "5x5 chroma smoothing", 0),
    MLVFS_OPTION("--fpm-dir=%s",        fpm_dir,                  0, "Directory with focus pixel maps (.fpm, MLV App format)", 0),
    MLVFS_OPTION("--index-dir=%s",      index_dir,                0, "Directory for MLVFS index (.IDX) files instead of next to the MLV files", 0),
    MLVFS_OPTION("--index-only",        index_only,               1, "Create the missing index files of --mlv-dir, print the progress and exit without mounting", 0),
    MLVFS_OPTION("--sampling-fix=%s",   sampling_fix,             0, "Per-clip sampling override: <MLV path relative to --mlv-dir>:<sx>x<sy>[,...] (e.g. M25-1745.MLV:3x1)", 0),
    MLVFS_OPTION("--no-focus-pixels",   no_focus_pixels,          1, "Do not fix focus pixels", 0),
    MLVFS_OPTION("--bad-pix",           fix_bad_pixels,           1, "Fix bad pixels (autodetected)", 0),
    MLVFS_OPTION("--really-bad-pix",    fix_bad_pixels,           2, "Aggressive bad pixel fix", 0),
    MLVFS_OPTION("--fix-pattern-noise", fix_pattern_noise,        1, "Fix row/column noise in shadows (slow)", 0),
    MLVFS_OPTION("--stripes",           fix_stripes,              1, "Vertical stripe correction in highlights (nonuniform column gains)", 0),
    MLVFS_OPTION("--deflicker=%d",      deflicker,                0, "Per-frame exposure compensation for flicker-free video\n"
                                          "                           (your raw processor must interpret the BaselineExposure DNG tag)",
"Dual ISO options"),
    MLVFS_OPTION("--dual-iso-preview",  dual_iso,                 1, "Preview Dual ISO files (fast)", 0),
    MLVFS_OPTION("--dual-iso",          dual_iso,                 2, "Render Dual ISO files (high quality)", 0),
    MLVFS_OPTION("--amaze-edge",        hdr_interpolation_method, 0, "Dual ISO: interpolation method (high quality)", 0),
    MLVFS_OPTION("--mean23",            hdr_interpolation_method, 1, "Dual ISO: interpolation method (fast)", 0),
    MLVFS_OPTION("--no-alias-map",      hdr_no_alias_map,         1, "Dual ISO: disable alias map", 0),
    MLVFS_OPTION("--alias-map",         hdr_no_alias_map,         0, "Dual ISO: enable alias map\n"
                                          "                           (live switch: SIGUSR1 -> --dual-iso-preview, SIGUSR2 -> --dual-iso)",
"Diagnostic options"),
    MLVFS_OPTION("--version",           version,                  1, "Display MLVFS version", 0),
    { FUSE_OPT_END }
};

static struct fuse_opt mlvfs_opts[sizeof(mlvfs_opts_ex) / sizeof(mlvfs_opts_ex[0])];

static void mlvfs_args_init()
{
    /* copy MLVFS options into a fuse-compatible data structure */
    int num_opts = sizeof(mlvfs_opts) / sizeof(mlvfs_opts[0]);
    for (int i = 0; i < num_opts; i++)
    {
        mlvfs_opts[i] = mlvfs_opts_ex[i].opt;
    }
}

static void display_help()
{
    printf("\n");

    /* display FUSE options */
    char * help_opts[] = {"mlvfs", "-h"};
#ifndef _WIN32
    fuse_main(2, help_opts, NULL, NULL);
#endif

    /* display MLVFS options */
    /* todo: print a description for each option */
    printf("\nMLVFS options:\n");
    int num_opts = sizeof(mlvfs_opts) / sizeof(mlvfs_opts[0]);
    for (int i = 0; i < num_opts; i++)
    {
        if (mlvfs_opts_ex[i].help)
        {
            printf("    %-22s %s\n", mlvfs_opts[i].templ, mlvfs_opts_ex[i].help);
        }
        
        if (mlvfs_opts_ex[i].next_group)
        {
            printf("\n- %s:\n", mlvfs_opts_ex[i].next_group);
        }
    }
    printf("\n");
}

int main(int argc, char **argv)
{
    mlvfs.mlv_path = NULL;
    mlvfs.chroma_smooth = 0;

    mlvfs_args_init();

    int res = 1;
    struct fuse_args args = FUSE_ARGS_INIT(argc, argv);
    
    if (fuse_opt_parse(&args, &mlvfs, mlvfs_opts, NULL) == -1)
    {
        exit(1);
    }

    parse_sampling_fixes(mlvfs.sampling_fix);

    /* before anything else: the default action of SIGUSR1/SIGUSR2 would kill the process */
    dual_iso_switch_init(mlvfs.dual_iso);

    if (mlvfs.index_dir)
    {
        // FUSE may chdir("/"), so make the path absolute now
        char abs_idx[PATH_MAX];
        if (realpath(mlvfs.index_dir, abs_idx))
            mlvfs_index_dir = strdup(abs_idx);
        else if (mlvfs.index_dir[0] == '/')
            mlvfs_index_dir = strdup(mlvfs.index_dir);
        else
        {
            char cwd[PATH_MAX];
            size_t n = strlen(mlvfs.index_dir) + PATH_MAX + 2;
            mlvfs_index_dir = (char*)malloc(n);
            if (mlvfs_index_dir && getcwd(cwd, sizeof(cwd)))
                snprintf(mlvfs_index_dir, n, "%s/%s", cwd, mlvfs.index_dir);
        }
    }

    if (mlvfs.version)
    {
        printf("Version: %s\n", VERSION);
        printf("Date:    %s\n", BUILD_DATE);
        res = 0;
    }
    else if (mlvfs.index_only && mlvfs.mlv_path != NULL)
    {
        res = build_missing_indexes(mlvfs.mlv_path);
    }
    else if (mlvfs.mlv_path != NULL)
    {
        //init luts
        get_raw2evf(0);
        get_raw2ev(0);
        get_ev2raw();
        
        char *expanded_path = NULL;

        // check if the directory actually exists
        struct stat file_stat;
        if ((stat(mlvfs.mlv_path, &file_stat) == 0) && S_ISDIR(file_stat.st_mode))
        {
            res = 0;
        }
        else
        {
            // try shell and wildcard expansion, taking just the first result
            
#ifdef _WIN32
            char expanded[MAX_PATH];
            ExpandEnvironmentStrings(mlvfs.mlv_path, expanded, sizeof(expanded));
            expanded_path = _strdup(expanded);
#else
            wordexp_t p;
            int status = wordexp(mlvfs.mlv_path, &p, 0);
            if(status == 0 && p.we_wordc > 0 && p.we_wordv[0])
            {
                expanded_path = strdup(p.we_wordv[0]);
            }
            else
            {
                err_printf("Shell expansion failed: %x", status);
            }
            wordfree(&p);
#endif
            if (expanded_path && (stat(expanded_path, &file_stat) == 0) && S_ISDIR(file_stat.st_mode))
            {
                // assume that p.we_wordc > 0
                free(mlvfs.mlv_path); // needs to be freed due to below pointer re-assignment
                mlvfs.mlv_path = expanded_path;
                res = 0;
            }
            else
            {
                err_printf("MLVFS: mlv path is not a directory\n");
            }
        }

        if(!res)
        {
            mlvfs_real_root = realpath(mlvfs.mlv_path, NULL);
            if(!mlvfs_real_root)
            {
                err_printf("MLVFS: cannot resolve the mlv path\n");
                res = 1;
            }
        }

        if(!res)
        {
            umask(0);
            res = fuse_main(args.argc, args.argv, &mlvfs_filesystem_operations, NULL);
        }

        free(expanded_path);
    }
    else
    {
        err_printf("MLVFS: no mlv path specified\n");
        display_help();
    }

    fuse_opt_free_args(&args);
    stripes_free_corrections();
    free_all_image_buffers();
    close_all_chunks();
    free_dng_attr_mappings();
    free_focus_pixel_maps();
    return res;
}
