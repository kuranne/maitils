#ifndef MAITILS_QUICKLOOK_FFI_H
#define MAITILS_QUICKLOOK_FFI_H

#ifdef __cplusplus
extern "C" {
#endif

/// Renders `file_path` using the optional TOML config at `config_path`.
/// Returns a heap-allocated UTF-8 JSON string that must be freed via `maitils_ql_free_string`.
char *maitils_ql_render_file(const char *file_path, const char *config_path);

/// Frees a string previously returned by `maitils_ql_render_file`.
void maitils_ql_free_string(char *ptr);

#ifdef __cplusplus
}
#endif

#endif
