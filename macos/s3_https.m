#include <curl/curl.h>
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

#define S3_MAX_MEM_BODY (32u * 1024u * 1024u)
#define S3_IO_BUF_SIZE (256u * 1024u)

static pthread_once_t s3_curl_once = PTHREAD_ONCE_INIT;
static void s3_curl_global_init_fn(void) {
    curl_global_init(CURL_GLOBAL_DEFAULT);
}

typedef struct {
    CURL *curl;
    uint8_t *body;
    size_t body_len;
    size_t body_cap;
    char etag[512];
    size_t etag_len;
    int64_t content_length;
    char bucket_region[128];
    size_t bucket_region_len;
    char error_msg[512];
    size_t error_len;
} TransfusionS3Client;

typedef struct {
    TransfusionS3Client *client;
    const char *download_path;
    FILE *download_fp;
    int download_opened;
    int download_failed;
    int body_overflow;
} S3WriteCtx;

typedef struct {
    const uint8_t *data;
    size_t len;
    size_t pos;
    FILE *fp;
    int read_failed;
} S3ReadCtx;

static void s3_set_error(TransfusionS3Client *c, const char *msg) {
    if (!c || !msg) return;
    size_t n = strlen(msg);
    if (n >= sizeof(c->error_msg)) n = sizeof(c->error_msg) - 1;
    memcpy(c->error_msg, msg, n);
    c->error_msg[n] = '\0';
    c->error_len = n;
}

static size_t s3_header_cb(char *buf, size_t size, size_t nitems, void *userdata) {
    size_t total = size * nitems;
    TransfusionS3Client *c = (TransfusionS3Client *)userdata;
    if (total >= 5 && strncasecmp(buf, "HTTP/", 5) == 0) {
        c->etag_len = 0;
        c->etag[0] = '\0';
        c->content_length = -1;
        c->bucket_region_len = 0;
        c->bucket_region[0] = '\0';
        return total;
    }
    const char *colon = memchr(buf, ':', total);
    if (!colon) return total;
    size_t name_len = (size_t)(colon - buf);
    const char *val = colon + 1;
    size_t val_len = total - name_len - 1;
    while (val_len > 0 && (*val == ' ' || *val == '\t')) { val++; val_len--; }
    while (val_len > 0 && (val[val_len - 1] == '\r' || val[val_len - 1] == '\n' ||
                           val[val_len - 1] == ' ' || val[val_len - 1] == '\t')) {
        val_len--;
    }
    if (name_len == 4 && strncasecmp(buf, "etag", 4) == 0) {
        if (val_len >= sizeof(c->etag)) val_len = sizeof(c->etag) - 1;
        memcpy(c->etag, val, val_len);
        c->etag[val_len] = '\0';
        c->etag_len = val_len;
    } else if (name_len == 14 && strncasecmp(buf, "content-length", 14) == 0) {
        char num[32];
        if (val_len > 0 && val_len < sizeof(num)) {
            memcpy(num, val, val_len);
            num[val_len] = '\0';
            char *end = NULL;
            long long parsed = strtoll(num, &end, 10);
            if (end && *end == '\0' && parsed >= 0) c->content_length = (int64_t)parsed;
        }
    } else if (name_len == 19 && strncasecmp(buf, "x-amz-bucket-region", 19) == 0) {
        if (val_len >= sizeof(c->bucket_region)) val_len = sizeof(c->bucket_region) - 1;
        memcpy(c->bucket_region, val, val_len);
        c->bucket_region[val_len] = '\0';
        c->bucket_region_len = val_len;
    }
    return total;
}

static size_t s3_write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
    size_t total = size * nmemb;
    if (total == 0) return 0;
    S3WriteCtx *ctx = (S3WriteCtx *)userdata;
    TransfusionS3Client *c = ctx->client;
    if (ctx->download_path != NULL) {
        long status = 0;
        curl_easy_getinfo(c->curl, CURLINFO_RESPONSE_CODE, &status);
        if (status == 200 || status == 206) {
            if (ctx->download_fp == NULL) {
                ctx->download_fp = fopen(ctx->download_path, "wb");
                if (ctx->download_fp == NULL) {
                    ctx->download_failed = 1;
                    s3_set_error(c, strerror(errno));
                    return 0;
                }
                ctx->download_opened = 1;
                setvbuf(ctx->download_fp, NULL, _IOFBF, S3_IO_BUF_SIZE);
            }
            if (fwrite(ptr, 1, total, ctx->download_fp) != total) {
                ctx->download_failed = 1;
                s3_set_error(c, strerror(errno));
                return 0;
            }
            return total;
        }
    }
    if (c->body_len + total > S3_MAX_MEM_BODY) {
        ctx->body_overflow = 1;
        s3_set_error(c, "S3 response body exceeded memory limit.");
        return 0;
    }
    if (c->body_len + total > c->body_cap) {
        size_t next_cap = c->body_cap ? c->body_cap : 16384u;
        while (next_cap < c->body_len + total) {
            next_cap *= 2u;
            if (next_cap > S3_MAX_MEM_BODY) next_cap = S3_MAX_MEM_BODY;
        }
        uint8_t *grown = (uint8_t *)realloc(c->body, next_cap);
        if (!grown) {
            ctx->body_overflow = 1;
            s3_set_error(c, "Out of memory reading S3 response.");
            return 0;
        }
        c->body = grown;
        c->body_cap = next_cap;
    }
    memcpy(c->body + c->body_len, ptr, total);
    c->body_len += total;
    return total;
}

static size_t s3_read_cb(char *buffer, size_t size, size_t nitems, void *userdata) {
    size_t max_bytes = size * nitems;
    S3ReadCtx *ctx = (S3ReadCtx *)userdata;
    if (ctx->fp != NULL) {
        size_t n = fread(buffer, 1, max_bytes, ctx->fp);
        if (n == 0 && ferror(ctx->fp)) {
            ctx->read_failed = 1;
            return CURL_READFUNC_ABORT;
        }
        return n;
    }
    if (ctx->pos >= ctx->len) return 0;
    size_t remain = ctx->len - ctx->pos;
    size_t take = remain < max_bytes ? remain : max_bytes;
    memcpy(buffer, ctx->data + ctx->pos, take);
    ctx->pos += take;
    return take;
}

static int s3_seek_cb(void *userdata, curl_off_t offset, int origin) {
    S3ReadCtx *ctx = (S3ReadCtx *)userdata;
    if (ctx->fp != NULL) {
        if (fseeko(ctx->fp, (off_t)offset, origin) != 0) return CURL_SEEKFUNC_FAIL;
        clearerr(ctx->fp);
        return CURL_SEEKFUNC_OK;
    }
    size_t target = 0;
    if (origin == SEEK_SET) {
        if (offset < 0 || (size_t)offset > ctx->len) return CURL_SEEKFUNC_FAIL;
        target = (size_t)offset;
    } else if (origin == SEEK_CUR) {
        if (offset < 0 && (size_t)(-offset) > ctx->pos) return CURL_SEEKFUNC_FAIL;
        if (offset > 0 && ctx->pos + (size_t)offset > ctx->len) return CURL_SEEKFUNC_FAIL;
        target = (size_t)((int64_t)ctx->pos + (int64_t)offset);
    } else if (origin == SEEK_END) {
        if (offset > 0 || (size_t)(-offset) > ctx->len) return CURL_SEEKFUNC_FAIL;
        target = ctx->len - (size_t)(-offset);
    } else {
        return CURL_SEEKFUNC_FAIL;
    }
    ctx->pos = target;
    return CURL_SEEKFUNC_OK;
}

static char *s3_cstr_dup(const uint8_t *ptr, size_t len) {
    char *out = (char *)malloc(len + 1);
    if (!out) return NULL;
    if (len > 0) memcpy(out, ptr, len);
    out[len] = '\0';
    return out;
}

uint64_t transfusion_s3_https_new(void) {
    pthread_once(&s3_curl_once, s3_curl_global_init_fn);
    TransfusionS3Client *c = (TransfusionS3Client *)calloc(1, sizeof(TransfusionS3Client));
    if (!c) return 0;
    c->curl = curl_easy_init();
    if (!c->curl) {
        free(c);
        return 0;
    }
    c->content_length = -1;
    return (uint64_t)(uintptr_t)c;
}

void transfusion_s3_https_free(uint64_t handle) {
    if (handle == 0) return;
    TransfusionS3Client *c = (TransfusionS3Client *)(uintptr_t)handle;
    if (c->curl) curl_easy_cleanup(c->curl);
    free(c->body);
    free(c);
}

int32_t transfusion_s3_https_request(
    uint64_t handle,
    const uint8_t *method_ptr, size_t method_len,
    const uint8_t *url_ptr, size_t url_len,
    const uint8_t *headers_ptr, size_t headers_len,
    const uint8_t *upload_path_ptr, size_t upload_path_len,
    const uint8_t *body_ptr, size_t body_len,
    const uint8_t *download_path_ptr, size_t download_path_len,
    const uint8_t *ca_bundle_ptr, size_t ca_bundle_len,
    int32_t connect_timeout_sec
) {
    if (handle == 0 || url_len == 0 || method_len == 0) return -1;
    TransfusionS3Client *c = (TransfusionS3Client *)(uintptr_t)handle;
    c->body_len = 0;
    c->etag_len = 0;
    c->etag[0] = '\0';
    c->content_length = -1;
    c->bucket_region_len = 0;
    c->bucket_region[0] = '\0';
    c->error_len = 0;
    c->error_msg[0] = '\0';

    char *method = s3_cstr_dup(method_ptr, method_len);
    char *url = s3_cstr_dup(url_ptr, url_len);
    char *upload_path = upload_path_len > 0 ? s3_cstr_dup(upload_path_ptr, upload_path_len) : NULL;
    char *download_path = download_path_len > 0 ? s3_cstr_dup(download_path_ptr, download_path_len) : NULL;
    char *ca_bundle = ca_bundle_len > 0 ? s3_cstr_dup(ca_bundle_ptr, ca_bundle_len) : NULL;
    if (!method || !url ||
        (upload_path_len > 0 && !upload_path) ||
        (download_path_len > 0 && !download_path) ||
        (ca_bundle_len > 0 && !ca_bundle)) {
        free(method); free(url); free(upload_path); free(download_path); free(ca_bundle);
        s3_set_error(c, "Out of memory preparing S3 request.");
        return -1;
    }

    // Reset options while keeping the handle's live keep-alive connections and TLS/DNS cache.
    curl_easy_reset(c->curl);

    char curl_err[CURL_ERROR_SIZE];
    curl_err[0] = '\0';
    curl_easy_setopt(c->curl, CURLOPT_ERRORBUFFER, curl_err);
    curl_easy_setopt(c->curl, CURLOPT_URL, url);
    curl_easy_setopt(c->curl, CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1);
    curl_easy_setopt(c->curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(c->curl, CURLOPT_TCP_KEEPALIVE, 1L);
    curl_easy_setopt(c->curl, CURLOPT_TCP_NODELAY, 1L);
    curl_easy_setopt(c->curl, CURLOPT_CONNECTTIMEOUT, (long)(connect_timeout_sec > 0 ? connect_timeout_sec : 10));
    curl_easy_setopt(c->curl, CURLOPT_LOW_SPEED_LIMIT, 1L);
    curl_easy_setopt(c->curl, CURLOPT_LOW_SPEED_TIME, 60L);
    curl_easy_setopt(c->curl, CURLOPT_SSL_VERIFYPEER, 1L);
    curl_easy_setopt(c->curl, CURLOPT_SSL_VERIFYHOST, 2L);
    curl_easy_setopt(c->curl, CURLOPT_BUFFERSIZE, 512L * 1024L);
    curl_easy_setopt(c->curl, CURLOPT_UPLOAD_BUFFERSIZE, 512L * 1024L);
    if (ca_bundle) {
        curl_easy_setopt(c->curl, CURLOPT_CAINFO, ca_bundle);
    }

    struct curl_slist *hdrs = NULL;
    hdrs = curl_slist_append(hdrs, "Expect:");
    hdrs = curl_slist_append(hdrs, "Accept:");
    size_t pos = 0;
    while (pos < headers_len) {
        size_t end = pos;
        while (end < headers_len && headers_ptr[end] != '\n') end++;
        size_t line_len = end - pos;
        if (line_len > 0 && headers_ptr[pos + line_len - 1] == '\r') line_len--;
        if (line_len > 0) {
            char *line = s3_cstr_dup(headers_ptr + pos, line_len);
            if (!line) {
                curl_slist_free_all(hdrs);
                free(method); free(url); free(upload_path); free(download_path); free(ca_bundle);
                s3_set_error(c, "Out of memory preparing S3 headers.");
                return -1;
            }
            hdrs = curl_slist_append(hdrs, line);
            free(line);
        }
        pos = end + 1;
    }
    curl_easy_setopt(c->curl, CURLOPT_HTTPHEADER, hdrs);

    S3WriteCtx wctx;
    memset(&wctx, 0, sizeof(wctx));
    wctx.client = c;
    wctx.download_path = download_path;

    S3ReadCtx rctx;
    memset(&rctx, 0, sizeof(rctx));

    curl_easy_setopt(c->curl, CURLOPT_HEADERFUNCTION, s3_header_cb);
    curl_easy_setopt(c->curl, CURLOPT_HEADERDATA, c);
    curl_easy_setopt(c->curl, CURLOPT_WRITEFUNCTION, s3_write_cb);
    curl_easy_setopt(c->curl, CURLOPT_WRITEDATA, &wctx);

    int32_t rc = 0;
    if (strcmp(method, "GET") == 0) {
        curl_easy_setopt(c->curl, CURLOPT_HTTPGET, 1L);
    } else if (strcmp(method, "HEAD") == 0) {
        curl_easy_setopt(c->curl, CURLOPT_NOBODY, 1L);
    } else if (strcmp(method, "DELETE") == 0) {
        curl_easy_setopt(c->curl, CURLOPT_CUSTOMREQUEST, "DELETE");
    } else if (strcmp(method, "PUT") == 0) {
        curl_easy_setopt(c->curl, CURLOPT_UPLOAD, 1L);
        curl_easy_setopt(c->curl, CURLOPT_READFUNCTION, s3_read_cb);
        curl_easy_setopt(c->curl, CURLOPT_READDATA, &rctx);
        curl_easy_setopt(c->curl, CURLOPT_SEEKFUNCTION, s3_seek_cb);
        curl_easy_setopt(c->curl, CURLOPT_SEEKDATA, &rctx);
        if (upload_path != NULL) {
            struct stat st;
            if (lstat(upload_path, &st) != 0 || !S_ISREG(st.st_mode)) {
                s3_set_error(c, "Cannot open regular local file for upload.");
                rc = -6;
            } else {
                rctx.fp = fopen(upload_path, "rb");
                if (!rctx.fp) {
                    s3_set_error(c, strerror(errno));
                    rc = -6;
                } else {
                    setvbuf(rctx.fp, NULL, _IOFBF, S3_IO_BUF_SIZE);
                    curl_easy_setopt(c->curl, CURLOPT_INFILESIZE_LARGE, (curl_off_t)st.st_size);
                }
            }
        } else {
            rctx.data = body_ptr;
            rctx.len = body_len;
            curl_easy_setopt(c->curl, CURLOPT_INFILESIZE_LARGE, (curl_off_t)body_len);
        }
    } else if (strcmp(method, "POST") == 0) {
        curl_easy_setopt(c->curl, CURLOPT_POST, 1L);
        curl_easy_setopt(c->curl, CURLOPT_POSTFIELDS, body_ptr ? (const char *)body_ptr : "");
        curl_easy_setopt(c->curl, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_len);
    } else {
        curl_easy_setopt(c->curl, CURLOPT_CUSTOMREQUEST, method);
    }

    if (rc == 0) {
        CURLcode res = curl_easy_perform(c->curl);
        // Seamlessly retry once on a fresh TCP+TLS connection if a cached keep-alive
        // socket was closed or reset by the server between requests.
        if (res != CURLE_OK && !wctx.download_failed && !rctx.read_failed && !wctx.body_overflow &&
            (res == CURLE_GOT_NOTHING || res == CURLE_RECV_ERROR || res == CURLE_SEND_ERROR ||
             res == CURLE_SEND_FAIL_REWIND || res == CURLE_PARTIAL_FILE)) {
            long num_connects = 0;
            curl_easy_getinfo(c->curl, CURLINFO_NUM_CONNECTS, &num_connects);
            if (num_connects == 0) {
                int can_retry = 1;
                if (rctx.fp != NULL) {
                    if (fseeko(rctx.fp, 0, SEEK_SET) != 0) can_retry = 0;
                    else clearerr(rctx.fp);
                } else {
                    rctx.pos = 0;
                }
                if (wctx.download_fp != NULL) {
                    fclose(wctx.download_fp);
                    wctx.download_fp = NULL;
                    if (download_path) unlink(download_path);
                    wctx.download_opened = 0;
                }
                if (can_retry) {
                    c->body_len = 0;
                    c->etag_len = 0;
                    c->etag[0] = '\0';
                    c->content_length = -1;
                    c->bucket_region_len = 0;
                    c->bucket_region[0] = '\0';
                    c->error_len = 0;
                    c->error_msg[0] = '\0';
                    curl_err[0] = '\0';
                    curl_easy_setopt(c->curl, CURLOPT_FRESH_CONNECT, 1L);
                    res = curl_easy_perform(c->curl);
                    curl_easy_setopt(c->curl, CURLOPT_FRESH_CONNECT, 0L);
                }
            }
        }
        if (rctx.fp) {
            fclose(rctx.fp);
            rctx.fp = NULL;
        }
        if (wctx.download_fp) {
            int close_err = fflush(wctx.download_fp) != 0;
            if (fclose(wctx.download_fp) != 0) close_err = 1;
            wctx.download_fp = NULL;
            if (close_err) {
                wctx.download_failed = 1;
                if (c->error_len == 0) s3_set_error(c, "Failed to flush downloaded file.");
            }
        }
        if (res != CURLE_OK || wctx.download_failed || rctx.read_failed || wctx.body_overflow) {
            if (download_path && wctx.download_opened) unlink(download_path);
            if (c->error_len == 0) {
                s3_set_error(c, curl_err[0] ? curl_err : curl_easy_strerror(res));
            }
            if (wctx.download_failed || rctx.read_failed) rc = -6;
            else if (res == CURLE_COULDNT_RESOLVE_HOST || res == CURLE_COULDNT_CONNECT || res == CURLE_COULDNT_RESOLVE_PROXY) rc = -2;
            else if (res == CURLE_SSL_CONNECT_ERROR || res == CURLE_PEER_FAILED_VERIFICATION ||
                     res == CURLE_SSL_CACERT_BADFILE || res == CURLE_SSL_CERTPROBLEM || res == CURLE_SSL_CIPHER) rc = -3;
            else if (res == CURLE_OPERATION_TIMEDOUT) rc = -4;
            else rc = -5;
        } else {
            long status = 0;
            curl_easy_getinfo(c->curl, CURLINFO_RESPONSE_CODE, &status);
            // Create or truncate empty 0-byte local file when server returned 200/206 with empty body.
            if (download_path && (status == 200 || status == 206) && !wctx.download_opened) {
                FILE *empty_fp = fopen(download_path, "wb");
                if (!empty_fp || fclose(empty_fp) != 0) {
                    s3_set_error(c, "Failed to create empty local file.");
                    rc = -6;
                } else {
                    rc = (int32_t)status;
                }
            } else {
                rc = (int32_t)status;
            }
        }
    }

    curl_slist_free_all(hdrs);
    free(method);
    free(url);
    free(upload_path);
    free(download_path);
    free(ca_bundle);
    return rc;
}

uint64_t transfusion_s3_https_body_len(uint64_t handle) {
    if (handle == 0) return 0;
    return ((TransfusionS3Client *)(uintptr_t)handle)->body_len;
}

uint64_t transfusion_s3_https_copy_body(uint64_t handle, uint8_t *dst, size_t cap) {
    if (handle == 0 || cap == 0) return 0;
    TransfusionS3Client *c = (TransfusionS3Client *)(uintptr_t)handle;
    size_t n = c->body_len < cap ? c->body_len : cap;
    if (n > 0) memcpy(dst, c->body, n);
    return n;
}

uint64_t transfusion_s3_https_copy_etag(uint64_t handle, uint8_t *dst, size_t cap) {
    if (handle == 0 || cap == 0) return 0;
    TransfusionS3Client *c = (TransfusionS3Client *)(uintptr_t)handle;
    size_t n = c->etag_len < cap ? c->etag_len : cap;
    if (n > 0) memcpy(dst, c->etag, n);
    return n;
}

int64_t transfusion_s3_https_content_length(uint64_t handle) {
    if (handle == 0) return -1;
    return ((TransfusionS3Client *)(uintptr_t)handle)->content_length;
}

uint64_t transfusion_s3_https_copy_region(uint64_t handle, uint8_t *dst, size_t cap) {
    if (handle == 0 || cap == 0) return 0;
    TransfusionS3Client *c = (TransfusionS3Client *)(uintptr_t)handle;
    size_t n = c->bucket_region_len < cap ? c->bucket_region_len : cap;
    if (n > 0) memcpy(dst, c->bucket_region, n);
    return n;
}

uint64_t transfusion_s3_https_copy_error(uint64_t handle, uint8_t *dst, size_t cap) {
    if (handle == 0 || cap == 0) return 0;
    TransfusionS3Client *c = (TransfusionS3Client *)(uintptr_t)handle;
    size_t n = c->error_len < cap ? c->error_len : cap;
    if (n > 0) memcpy(dst, c->error_msg, n);
    return n;
}
