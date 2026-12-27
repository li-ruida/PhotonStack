#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Version 1 describes scheduling and ownership, not permission to overwrite.
// The producer and the app still validate the destination and actual products.
typedef enum PhotonStackWorkClass {
    PHOTONSTACK_INTERACTIVE, PHOTONSTACK_REVIEW, PHOTONSTACK_IMAGE, PHOTONSTACK_SEQUENCE
} PhotonStackWorkClass;
typedef enum PhotonStackOutputPolicy {
    PHOTONSTACK_STAGED, PHOTONSTACK_CREATE_ONLY, PHOTONSTACK_WORKFLOW_OWNED
} PhotonStackOutputPolicy;

typedef struct PhotonStackTaskOptions {
    uint8_t outputDirectory;
    uint8_t recipe;
    uint8_t fitsOriginal;
    uint8_t statisticsReference;
    uint8_t cleanSequence;
} PhotonStackTaskOptions;

typedef struct PhotonStackProcessingTask {
    PhotonStackWorkClass work;
    PhotonStackOutputPolicy output;
    uint8_t pauseAtCheckpoints;
} PhotonStackProcessingTask;

PhotonStackProcessingTask photonstack_describe_task_v1(const char* command, PhotonStackTaskOptions options);

// Sample on job admission. A zero allowance still permits serial execution.
uint64_t photonstack_optional_memory_bytes_v1(void);

#ifdef __APPLE__
// A private, immediately unlinked shared-memory handle. The owner closes
// it like a normal descriptor. Transfer precedes any pause commands.
int photonstack_create_review_memory_v1(void);
int photonstack_send_review_memory_v1(int socket, int descriptor);
#endif

// Pure admission policy shared by desktop hosts. The host owns the queue
// and returns the granted bytes when its worker has actually exited.
typedef struct PhotonStackImageAdmission {
    uint64_t optionalBytes;
    uint8_t admitted;
} PhotonStackImageAdmission;

PhotonStackImageAdmission photonstack_image_admission_v1(uint64_t budget, uint64_t reserved,
                                                         uint32_t capacity, uint32_t active);

#ifdef __cplusplus
}
#endif
