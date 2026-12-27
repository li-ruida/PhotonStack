#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Stable recipe vocabulary. Returned strings have static lifetime. Inputs are
// ordered because their position contributes to the persisted graph digest.
size_t ps_workflow_stage_count(void);
const char *ps_workflow_stage(size_t index);
const char *ps_workflow_dependency(size_t stage, size_t input);
// Unknown fields invalidate the entire pipeline, starting at "sources".
const char *ps_workflow_field_stage(const char *key, size_t length);
// The disposable checkpoint ends before assessment. This is independent of
// saved display/receipt hashes, which must keep their original stage names.
int ps_workflow_field_in_checkpoint(const char *key, size_t length);

#ifdef __cplusplus
}
#endif
