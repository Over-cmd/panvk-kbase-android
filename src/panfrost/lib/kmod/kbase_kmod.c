/*
 * Copyright © 2026 Collabora, Ltd.
 * SPDX-License-Identifier: MIT
 *
 * kmod backend for the ARM Mali kbase kernel driver (/dev/mali*).
 * Adjusted for ARM Mali-G52 (Bifrost arch 7, JM driver uAPI 11.x) on
 * Unisoc Tiger T618.
 */

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <linux/dma-buf.h>
#include <linux/dma-heap.h>
#include <math.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#ifdef __ANDROID__
#include <dlfcn.h>
#endif

#include "util/list.h"
#include "util/log.h"
#include "util/macros.h"
#include "util/os_time.h"
#include "util/u_atomic.h"
#include "util/u_debug.h"
#include "util/u_math.h"

#include "drm-uapi/mali_kbase_ioctl.h"
#include "drm-uapi/panthor_drm.h"

#include "kbase_kmod.h"

/* ION new-ABI uapi (<linux/ion.h> is not in the NDK). */
struct kbase_ion_alloc {
   uint64_t len;
   uint32_t heap_id_mask;
   uint32_t flags;
   uint32_t fd;
   uint32_t unused;
};

struct kbase_ion_heap_data {
   char name[32];
   uint32_t type;
   uint32_t heap_id;
   uint32_t reserved[3];
};

struct kbase_ion_heap_query {
   uint32_t cnt;
   uint32_t reserved0;
   uint64_t heaps;
   uint32_t reserved1;
   uint32_t reserved2;
};

#define KBASE_ION_IOC_ALLOC      _IOWR('I', 0, struct kbase_ion_alloc)
#define KBASE_ION_IOC_HEAP_QUERY _IOWR('I', 8, struct kbase_ion_heap_query)

#include "pan_kmod_backend.h"
#include "pan_props.h"
#include "pan_trace.h"

const struct pan_kmod_ops kbase_kmod_ops;

/* -------------------------------------------------------------------------
 * Internal device / BO / VM objects
 * ---------------------------------------------------------------------- */

struct base_jd_udata {
   __u64 blob[2];
};

struct base_jd_atom {
   __u64 jc;
   struct base_jd_udata udata;
   __u64 extres_list;
   __u16 nr_extres;
   __u8 jit_id[2];
   struct {
      __u8 atom_id;
      __u8 dependency_type;
   } pre_dep[2];
   __u8 atom_number;
   __u8 prio;
   __u8 device_nr;
   __u8 jobslot;
   __u32 core_req;
   __u8 renderpass_id;
   __u8 padding[15];
};

/* JM-only memory flag (mali_base_jm_kernel.h). */
#define KBASE_JM_MEM_TILER_ALIGN_TOP ((uint64_t)1 << 20)

#define BASE_JD_EVENT_DONE     0x01
#define BASE_JD_EVENT_ERR_MASK 0x40

struct base_jd_event_v2 {
   __u32 event_code;
   __u8 atom_number;
   __u8 padding[3];
   struct base_jd_udata udata;
};

#define KBASE_MAX_ATOMS 256

struct kbase_atom_slot {
   uint64_t atom_number;
   struct pan_kmod_bo *bos[8];
   uint32_t nbo;
   uint32_t core_req;
   bool completed;
   bool errored;
   uint32_t waiters;
};

struct kbase_kmod_dev {
   struct pan_kmod_dev base;

   bool is_csf;
   uint32_t coherency_mode;
   bool coherent_pools;
   struct drm_panthor_csif_info csif_info;

   void *tracking_page;
   void *user_reg_page;

   uint32_t next_handle;

   int dma_heap_fd;
   int dma_heap_uncached_fd;
   bool csf_import_sync;

   bool heap_is_ion;
   uint32_t ion_heap_mask;

   uint32_t csf_error;
   uint32_t group_create_layout;
   uint32_t heap_init_layout;

   uint32_t mem_alloc_path;
#define KBASE_MEM_ALLOC_PATH_EX     1
#define KBASE_MEM_ALLOC_PATH_LEGACY 2

   struct {
      simple_mtx_t lock;
      base_kcpu_queue_id id;
      bool valid;
      bool pending;
      uint64_t addr;
      uint64_t target_minus_one;
      int fence_fd;
   } kcpu;

   struct {
      simple_mtx_t lock;
      base_kcpu_queue_id id;
      bool valid;
   } kcpu_export;

   simple_mtx_t atoms_lock;
   simple_mtx_t atoms_read_lock;
   struct kbase_atom_slot atoms[KBASE_MAX_ATOMS];
   uint64_t next_atom_number;
   unsigned atom_stride;
   bool atom_seq_nr;
   uint32_t last_event_code[KBASE_MAX_ATOMS];
   bool atom_failed[KBASE_MAX_ATOMS];
   uint64_t last_done_atom_ctx[KBASE_MAX_ATOMS];
   uint32_t last_done_code_ctx[KBASE_MAX_ATOMS];

   /* Non-coherent CPU-mapped dma-buf imports (G52 JM / host-visible). */
   simple_mtx_t nc_lock;
   struct list_head nc_bos;
};

struct kbase_kmod_vm {
   struct pan_kmod_vm base;
};

struct kbase_kmod_bo {
   struct pan_kmod_bo base;

   uint64_t gpu_va;
   void *cpu_ptr;
   void *gpu_mapping;
   int dmabuf_fd;

   bool owns_cpu_mapping;
   bool same_va;
   bool cpu_gpu_coherent;

   bool nc_listed;
   struct list_head nc_link;
};

bool
kbase_kmod_supports_dmabuf(const struct pan_kmod_dev *dev)
{
   const struct kbase_kmod_dev *kbase_dev =
      container_of(dev, const struct kbase_kmod_dev, base);

   return kbase_dev->dma_heap_fd >= 0;
}

uint64_t
kbase_kmod_page_size(void)
{
   static uint64_t page_size;

   if (!page_size) {
      long ps = sysconf(_SC_PAGESIZE);
      page_size = ps > 0 ? (uint64_t)ps : 4096;
   }
   return page_size;
}

#define KBASE_MMAP_HANDLE(h) (((h) >> 12) * kbase_kmod_page_size())

/* -------------------------------------------------------------------------
 * GPU properties blob parsing helpers
 * ---------------------------------------------------------------------- */

static uint64_t
kbase_gpuprop_get(const uint8_t *buf, size_t buf_size,
                  uint32_t target_key, uint64_t default_val)
{
   size_t offset = 0;

   while (offset + 4 <= buf_size) {
      uint32_t hdr;
      memcpy(&hdr, buf + offset, 4);
      offset += 4;

      uint32_t key = hdr >> 2;
      uint32_t size_code = hdr & 0x3;
      uint32_t val_size = 1u << size_code;

      if (offset + val_size > buf_size)
         break;

      if (key == target_key) {
         uint64_t val = 0;
         memcpy(&val, buf + offset, val_size);
         return val;
      }

      offset += val_size;
   }

   return default_val;
}

static uint8_t *
kbase_get_gpuprops(int fd, size_t *out_size)
{
   struct kbase_ioctl_get_gpuprops req = { 0 };
   int ret = ioctl(fd, KBASE_IOCTL_GET_GPUPROPS, &req);
   if (ret < 0) {
      mesa_loge("kbase: KBASE_IOCTL_GET_GPUPROPS (probe) failed: %s",
                strerror(errno));
      return NULL;
   }

   size_t size = (size_t)ret;
   if (size == 0) {
      mesa_loge("kbase: KBASE_IOCTL_GET_GPUPROPS returned zero size");
      return NULL;
   }

   uint8_t *buf = malloc(size);
   if (!buf)
      return NULL;

   req.buffer = (uintptr_t)buf;
   req.size = (uint32_t)size;

   ret = ioctl(fd, KBASE_IOCTL_GET_GPUPROPS, &req);
   if (ret < 0) {
      mesa_loge("kbase: KBASE_IOCTL_GET_GPUPROPS (fill) failed: %s",
                strerror(errno));
      free(buf);
      return NULL;
   }

   *out_size = size;
   return buf;
}

#define KBASE_COHERENCY_UNREPORTED UINT32_MAX

static const char *
kbase_coherency_mode_str(uint32_t mode)
{
   switch (mode) {
   case DRM_PANTHOR_GPU_COHERENCY_ACE_LITE:
      return "ACE-Lite";
   case DRM_PANTHOR_GPU_COHERENCY_ACE:
      return "ACE";
   case DRM_PANTHOR_GPU_COHERENCY_NONE:
      return "none";
   case KBASE_COHERENCY_UNREPORTED:
      return "not reported";
   default:
      return "unknown";
   }
}

static void
kbase_dev_query_props(struct kbase_kmod_dev *kbase_dev,
                      const uint8_t *buf, size_t buf_size)
{
   struct pan_kmod_dev_props *props = &kbase_dev->base.props;

   uint32_t raw_gpu_id = (uint32_t)kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_RAW_GPU_ID, 0);

   if (raw_gpu_id) {
      props->gpu_id = ((uint64_t)(raw_gpu_id & 0xffff0000u)) |
                      (uint64_t)(raw_gpu_id & 0xffffu);
   } else {
      uint32_t product_id     = (uint32_t)kbase_gpuprop_get(
         buf, buf_size, KBASE_GPUPROP_PRODUCT_ID, 0);
      uint32_t major_revision = (uint32_t)kbase_gpuprop_get(
         buf, buf_size, KBASE_GPUPROP_MAJOR_REVISION, 0);
      uint32_t minor_revision = (uint32_t)kbase_gpuprop_get(
         buf, buf_size, KBASE_GPUPROP_MINOR_REVISION, 0);
      uint32_t version_status = (uint32_t)kbase_gpuprop_get(
         buf, buf_size, KBASE_GPUPROP_VERSION_STATUS, 0);

      props->gpu_id = ((uint64_t)product_id << 16) |
                      ((uint64_t)(major_revision & 0xf) << 12) |
                      ((uint64_t)(minor_revision & 0xff) << 4) |
                      (uint64_t)(version_status & 0xf);
   }

   props->gpu_variant = (uint32_t)kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_RAW_CORE_FEATURES, 0) & 0xff;

   props->shader_present = kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_RAW_SHADER_PRESENT, 0);
   props->tiler_features = (uint32_t)kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_RAW_TILER_FEATURES, 0);
   props->mem_features = (uint32_t)kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_RAW_MEM_FEATURES, 0);
   props->mmu_features = (uint32_t)kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_RAW_MMU_FEATURES, 0);

   STATIC_ASSERT(ARRAY_SIZE(props->texture_features) == 4);
   for (unsigned i = 0; i < 3; i++) {
      props->texture_features[i] = (uint32_t)kbase_gpuprop_get(
         buf, buf_size,
         KBASE_GPUPROP_RAW_TEXTURE_FEATURES_0 + i, 0);
   }
   props->texture_features[3] = (uint32_t)kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_RAW_TEXTURE_FEATURES_3, 0);

   props->afbc_features = 0;

   props->max_threads_per_core = (uint32_t)kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_RAW_THREAD_MAX_THREADS, 0);
   props->max_threads_per_wg = (uint32_t)kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_RAW_THREAD_MAX_WORKGROUP_SIZE, 0);

   uint32_t thread_features = (uint32_t)kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_RAW_THREAD_FEATURES, 0);
   props->max_tasks_per_core = MAX2(thread_features >> 24, 1);
   props->num_registers_per_core = thread_features & 0xffff;

   props->max_tls_instance_per_core = (uint32_t)kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_TLS_ALLOC, 0);
   if (!props->max_tls_instance_per_core)
      props->max_tls_instance_per_core = props->max_threads_per_core;

   if (!props->num_registers_per_core) {
      unsigned arch = pan_arch(props->gpu_id);
      switch (arch) {
      case 4:
      case 5:
         props->num_registers_per_core = props->max_threads_per_core * 4;
         break;
      case 6:
         props->num_registers_per_core = props->max_threads_per_core * 64;
         break;
      default:
         props->num_registers_per_core = props->max_threads_per_core * 32;
         break;
      }
   }

   const uint64_t coherency_raw = kbase_gpuprop_get(
      buf, buf_size, KBASE_GPUPROP_RAW_COHERENCY_MODE, UINT64_MAX);
   kbase_dev->coherency_mode = coherency_raw == UINT64_MAX
                                  ? KBASE_COHERENCY_UNREPORTED
                                  : (uint32_t)coherency_raw;

   /* Keep explicit CPU cache maintenance active on G52 kbase unless the
    * region itself is BASE_MEM_COHERENT_SYSTEM. */
   props->is_io_coherent = false;
   props->gpu_can_query_timestamp = (props->gpu_id != 0);

   const bool strict_clock =
      debug_get_bool_option("PANVK_KBASE_STRICT_DEVICE_CLOCK", true);
   const uint32_t mode_114 =
      kbase_dev->coherency_mode == KBASE_COHERENCY_UNREPORTED
         ? 0
         : kbase_dev->coherency_mode;
   props->timestamp_device_coherent = !strict_clock && mode_114 != 0;

   const bool pools_wanted =
      debug_get_bool_option("PANVK_KBASE_COHERENT_POOLS", false);
   kbase_dev->coherent_pools =
      pools_wanted && kbase_dev->is_csf &&
      (kbase_dev->coherency_mode == DRM_PANTHOR_GPU_COHERENCY_ACE_LITE ||
       kbase_dev->coherency_mode == DRM_PANTHOR_GPU_COHERENCY_ACE);

   mesa_logi("kbase: coherency mode %u (%s), shaderDeviceClock %s",
             kbase_dev->coherency_mode,
             kbase_coherency_mode_str(kbase_dev->coherency_mode),
             props->timestamp_device_coherent ? "on" : "off");

   props->timestamp_frequency = 0;
#if defined(__aarch64__)
   uint64_t cntfrq;
   __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(cntfrq));
   props->timestamp_frequency = cntfrq;
#endif
   if (props->timestamp_frequency)
      props->timestamp_cycles_to_ns_factor =
         1000000000.0 / props->timestamp_frequency;

   props->allowed_group_priorities_mask =
      PAN_KMOD_GROUP_ALLOW_PRIORITY_MEDIUM |
      PAN_KMOD_GROUP_ALLOW_PRIORITY_LOW;

   props->pgsize_bitmap = PAN_PGSIZE_4K;

   props->supported_bo_flags = PAN_KMOD_BO_FLAG_EXECUTABLE |
                                PAN_KMOD_BO_FLAG_ALLOC_ON_FAULT |
                                PAN_KMOD_BO_FLAG_NO_MMAP |
                                PAN_KMOD_BO_FLAG_WB_MMAP |
                                PAN_KMOD_BO_FLAG_GPU_UNCACHED |
                                PAN_KMOD_BO_FLAG_CSF_EVENT;

   if (!debug_get_bool_option("PANVK_KBASE_ZERO_ALL", false))
      props->supported_bo_flags |= PAN_KMOD_BO_FLAG_NO_ZERO;
}

/* -------------------------------------------------------------------------
 * Timestamp frequency calibration (Mali-G52 / Tiger T618)
 * ---------------------------------------------------------------------- */

static bool
kbase_ts_sample(int fd, uint64_t *ts, uint64_t *ns)
{
   union kbase_ioctl_get_cpu_gpu_timeinfo req = {
      .in.request_flags =
         BASE_TIMEINFO_MONOTONIC_FLAG | BASE_TIMEINFO_TIMESTAMP_FLAG,
   };

   if (ioctl(fd, KBASE_IOCTL_GET_CPU_GPU_TIMEINFO, &req))
      return false;

   *ts = req.out.timestamp;
   *ns = req.out.sec * 1000000000ull + req.out.nsec;
   return true;
}

static const double kbase_ts_common_rates[] = {
   13e6, 19.2e6, 24e6, 25e6, 26e6, 38.4e6, 50e6, 52e6, 100e6,
};

static const char *
kbase_ts_measure(int fd, int ms, double *meas, double f[2], int *eno)
{
   uint64_t ts[3], ns[3];
   for (unsigned i = 0; i < 3; i++) {
      unsigned polls = 0;
      do {
         if (polls++) {
            struct timespec d = { .tv_nsec = 100000 };
            while (nanosleep(&d, &d) && errno == EINTR)
               ;
         }
         if (!kbase_ts_sample(fd, &ts[i], &ns[i])) {
            *eno = errno;
            return "TIMEINFO failed";
         }
      } while (i && ns[i] < ns[i - 1] + (uint64_t)ms * 1000000ull &&
               polls < 100000);
   }

   for (unsigned i = 0; i < 2; i++) {
      if (ns[i + 1] <= ns[i] || ts[i + 1] <= ts[i])
         return "counter not advancing";
      f[i] = (double)(ts[i + 1] - ts[i]) * 1e9 / (double)(ns[i + 1] - ns[i]);
   }

   *meas = (f[0] + f[1]) / 2.0;
   if (fabs(f[0] - f[1]) > 0.02 * *meas || *meas < 1e6 || *meas > 1e9)
      return "unstable";
   return NULL;
}

static void
kbase_ts_set_frequency(struct pan_kmod_dev_props *props, uint64_t freq)
{
   props->timestamp_frequency = freq;
   props->timestamp_cycles_to_ns_factor = 1000000000.0 / freq;
}

static void
kbase_calibrate_timestamp_frequency(int fd, bool is_csf,
                                    struct pan_kmod_dev_props *props)
{
   const char *env = getenv("PANVK_KBASE_TS_CALIBRATE");
   const int mode = (env && env[0]) ? atoi(env) : -1;
   const bool no_cntfrq = !props->timestamp_frequency;

   if (!props->gpu_can_query_timestamp) {
      mesa_logi("kbase: timestamp calibration: no GPU timestamps (gpu_id 0)");
      return;
   }
   if (mode == 0) {
      mesa_logi("kbase: timestamp calibration off: cntfrq %" PRIu64 " Hz%s",
                props->timestamp_frequency,
                no_cntfrq ? ", timestampPeriod 0" : "");
      return;
   }
   if (mode < 0 && is_csf && !no_cntfrq) {
      mesa_logi("kbase: timestamp calibration: CSF, keeping cntfrq %" PRIu64
                " Hz", props->timestamp_frequency);
      return;
   }

   const char *ms_env = getenv("PANVK_KBASE_TS_CAL_MS");
   int ms = (ms_env && ms_env[0]) ? atoi(ms_env) : 5;
   if (ms < 1 || ms > 1000)
      ms = 5;

   double meas = 0, f[2] = { 0, 0 };
   int eno = 0;
   const char *err = kbase_ts_measure(fd, ms, &meas, f, &eno);
   if (err && no_cntfrq) {
      const int ms2 = MIN2(ms * 4, 1000);
      eno = 0;
      err = kbase_ts_measure(fd, ms2, &meas, f, &eno);
   }

   if (err) {
      if (no_cntfrq) {
         props->gpu_can_query_timestamp = false;
         mesa_logw("kbase: timestamp calibration failed (%s%s%s): timestamps disabled",
                   err, eno ? ": " : "", eno ? strerror(eno) : "");
      } else {
         mesa_logi("kbase: timestamp calibration: %s, keeping %" PRIu64 " Hz",
                   err, props->timestamp_frequency);
      }
      return;
   }

   if (no_cntfrq) {
      uint64_t freq = (uint64_t)(meas / 1000.0 + 0.5) * 1000;
      double best = 0.03;
      for (unsigned i = 0; i < ARRAY_SIZE(kbase_ts_common_rates); i++) {
         const double r = kbase_ts_common_rates[i];
         const double d = fabs(meas - r) / r;
         if (d <= best) {
            best = d;
            freq = (uint64_t)(r + 0.5);
         }
      }
      mesa_logw("kbase: cntfrq_el0 is 0; measured GPU counter at %.0f Hz -> %" PRIu64 " Hz",
                meas, freq);
      kbase_ts_set_frequency(props, freq);
      return;
   }

   const double cpu = (double)props->timestamp_frequency;
   if (fabs(meas - cpu) <= 0.10 * cpu || (mode < 0 && meas < cpu)) {
      mesa_logi("kbase: timestamp calibration: %.0f Hz, keeping cntfrq %" PRIu64 " Hz",
                meas, props->timestamp_frequency);
      return;
   }

   uint64_t freq = (uint64_t)(meas + 0.5);
   for (int k = -2; k <= 2; k++) {
      if (!k)
         continue;
      const double snap = k > 0 ? cpu * (1 << k) : cpu / (1 << -k);
      if (fabs(meas - snap) <= 0.03 * snap) {
         freq = (uint64_t)(snap + 0.5);
         break;
      }
   }

   mesa_logw("kbase: GPU timestamp counter at %.0f Hz vs cntfrq %" PRIu64
             " Hz -> using %" PRIu64 " Hz",
             meas, props->timestamp_frequency, freq);
   kbase_ts_set_frequency(props, freq);
}

/* -------------------------------------------------------------------------
 * Device creation / destruction (Mali-G52 JM on Tiger T618)
 * ---------------------------------------------------------------------- */

static int
kbase_query_csif_info(int fd, struct drm_panthor_csif_info *csif)
{
   union kbase_ioctl_cs_get_glb_iface req = { 0 };
   if (ioctl(fd, KBASE_IOCTL_CS_GET_GLB_IFACE, &req) < 0)
      return -1;

   uint32_t group_num = req.out.group_num;
   uint32_t total_stream_num = req.out.total_stream_num;
   if (!group_num || !total_stream_num)
      return -1;

   struct basep_cs_group_control *groups = calloc(group_num, sizeof(*groups));
   struct basep_cs_stream_control *streams = calloc(total_stream_num, sizeof(*streams));
   if (!groups || !streams) {
      free(groups);
      free(streams);
      return -1;
   }

   req.in.max_group_num = group_num;
   req.in.max_total_stream_num = total_stream_num;
   req.in.groups_ptr = (uintptr_t)groups;
   req.in.streams_ptr = (uintptr_t)streams;

   if (ioctl(fd, KBASE_IOCTL_CS_GET_GLB_IFACE, &req) < 0) {
      free(groups);
      free(streams);
      return -1;
   }

   uint32_t stream_features = streams[0].features;
   uint32_t scoreboard_slot_count = (stream_features >> 8) & 0xff;
   uint32_t cs_reg_count = (stream_features & 0xff) + 1;

   *csif = (struct drm_panthor_csif_info){
      .csg_slot_count = group_num,
      .cs_slot_count = groups[0].stream_num,
      .cs_reg_count = cs_reg_count,
      .scoreboard_slot_count =
         (scoreboard_slot_count - 1) < 16 ? scoreboard_slot_count : 8,
      .unpreserved_cs_reg_count = 4,
   };

   free(groups);
   free(streams);
   return 0;
}

const struct drm_panthor_csif_info *
kbase_kmod_get_csif_props(const struct pan_kmod_dev *dev)
{
   assert(dev->ops == &kbase_kmod_ops);
   struct kbase_kmod_dev *kbase_dev =
      container_of(dev, struct kbase_kmod_dev, base);
   assert(kbase_dev->is_csf);
   return &kbase_dev->csif_info;
}

uint32_t
kbase_kmod_get_flush_id(const struct pan_kmod_dev *dev)
{
   struct kbase_kmod_dev *kbase_dev =
      container_of(dev, struct kbase_kmod_dev, base);

   if (!kbase_dev->user_reg_page)
      return 0;

   return *(volatile uint32_t *)((uint8_t *)kbase_dev->user_reg_page +
                                 CS_USER_REG_LATEST_FLUSH);
}

/* -------------------------------------------------------------------------
 * CSF helpers (kept for pan_kmod_ops / ABI compatibility)
 * ---------------------------------------------------------------------- */

#define KBASE_GROUP_CREATE_IN(cs_count)                                        \
   .tiler_mask = 1, .fragment_mask = ~0ull, .compute_mask = ~0ull,            \
   .cs_min = (cs_count), .priority = 0, .tiler_max = 1, .fragment_max = 64,   \
   .compute_max = 64

static int
kbase_csf_group_create_ioctl(int fd, unsigned layout, bool fault_report,
                             uint32_t cs_queue_count, uint32_t *group_handle)
{
   if (layout == 112) {
      union kbase_ioctl_cs_queue_group_create req = {
         .in = { KBASE_GROUP_CREATE_IN(cs_queue_count),
                 .cs_fault_report_enable = fault_report },
      };
      if (ioctl(fd, KBASE_IOCTL_CS_QUEUE_GROUP_CREATE, &req))
         return -1;
      *group_handle = req.out.group_handle;
   } else if (layout == 40) {
      union kbase_ioctl_cs_queue_group_create_1_18 req = {
         .in = { KBASE_GROUP_CREATE_IN(cs_queue_count) },
      };
      if (ioctl(fd, KBASE_IOCTL_CS_QUEUE_GROUP_CREATE_1_18, &req))
         return -1;
      *group_handle = req.out.group_handle;
   } else {
      union kbase_ioctl_cs_queue_group_create_1_6 req = {
         .in = { KBASE_GROUP_CREATE_IN(cs_queue_count) },
      };
      if (ioctl(fd, KBASE_IOCTL_CS_QUEUE_GROUP_CREATE_1_6, &req))
         return -1;
      *group_handle = req.out.group_handle;
   }
   return 0;
}

int
kbase_kmod_csf_group_create(struct pan_kmod_dev *dev, uint32_t cs_queue_count,
                            uint32_t *group_handle)
{
   struct kbase_kmod_dev *kbase_dev =
      container_of(dev, struct kbase_kmod_dev, base);
   const bool fault_report =
      pan_kmod_driver_version_at_least(&dev->driver, 1, 25);
   unsigned layouts[3], n;
   int err = 0;

   layouts[0] = p_atomic_read(&kbase_dev->group_create_layout);
   n = layouts[0] ? 1
                  : kbase_csf_group_create_layouts(dev->driver.version.major,
                                                   dev->driver.version.minor,
                                                   layouts);

   for (unsigned i = 0; i < n; i++) {
      if (kbase_csf_group_create_ioctl(dev->fd, layouts[i], fault_report,
                                       cs_queue_count, group_handle) == 0) {
         p_atomic_cmpxchg(&kbase_dev->group_create_layout, 0, layouts[i]);
         return 0;
      }
      err = errno;
      if (err != EINVAL && err != ENOTTY)
         break;
   }

   mesa_loge("kbase: KBASE_IOCTL_CS_QUEUE_GROUP_CREATE failed: %s",
             strerror(err));
   return -1;
}

void
kbase_kmod_csf_group_destroy(struct pan_kmod_dev *dev, uint32_t group_handle)
{
   struct kbase_ioctl_cs_queue_group_term req = { .group_handle = group_handle };
   if (ioctl(dev->fd, KBASE_IOCTL_CS_QUEUE_GROUP_TERMINATE, &req))
      mesa_loge("kbase: KBASE_IOCTL_CS_QUEUE_GROUP_TERMINATE failed: %s",
                strerror(errno));
}

void *
kbase_kmod_csf_queue_bind(struct pan_kmod_dev *dev, uint32_t group_handle,
                          uint32_t csi_index, uint64_t ringbuf_va,
                          uint32_t ringbuf_size)
{
   struct kbase_ioctl_cs_queue_register reg = {
      .buffer_gpu_addr = ringbuf_va,
      .buffer_size = ringbuf_size,
      .priority = 0,
   };
   if (ioctl(dev->fd, KBASE_IOCTL_CS_QUEUE_REGISTER, &reg))
      return NULL;

   union kbase_ioctl_cs_queue_bind bind = {
      .in = {
         .buffer_gpu_addr = ringbuf_va,
         .group_handle = group_handle,
         .csi_index = csi_index,
      },
   };
   if (ioctl(dev->fd, KBASE_IOCTL_CS_QUEUE_BIND, &bind)) {
      struct kbase_ioctl_cs_queue_terminate term = { .buffer_gpu_addr = ringbuf_va };
      ioctl(dev->fd, KBASE_IOCTL_CS_QUEUE_TERMINATE, &term);
      return NULL;
   }

   void *user_io = mmap(NULL, BASEP_QUEUE_NR_MMAP_USER_PAGES * kbase_kmod_page_size(),
                        PROT_READ | PROT_WRITE, MAP_SHARED, dev->fd,
                        bind.out.mmap_handle);
   if (user_io == MAP_FAILED) {
      struct kbase_ioctl_cs_queue_terminate term = { .buffer_gpu_addr = ringbuf_va };
      ioctl(dev->fd, KBASE_IOCTL_CS_QUEUE_TERMINATE, &term);
      return NULL;
   }

   return user_io;
}

void
kbase_kmod_csf_queue_term(struct pan_kmod_dev *dev, uint64_t ringbuf_va,
                          void *user_io)
{
   if (user_io)
      munmap(user_io, BASEP_QUEUE_NR_MMAP_USER_PAGES * kbase_kmod_page_size());

   struct kbase_ioctl_cs_queue_terminate term = { .buffer_gpu_addr = ringbuf_va };
   ioctl(dev->fd, KBASE_IOCTL_CS_QUEUE_TERMINATE, &term);
}

int
kbase_kmod_csf_queue_kick(struct pan_kmod_dev *dev, uint64_t ringbuf_va)
{
   struct kbase_ioctl_cs_queue_kick kick = { .buffer_gpu_addr = ringbuf_va };
   return ioctl(dev->fd, KBASE_IOCTL_CS_QUEUE_KICK, &kick) ? -1 : 0;
}

int
kbase_kmod_csf_wait_event(struct pan_kmod_dev *dev, int64_t timeout_ns)
{
   struct pollfd pfd = { .fd = dev->fd, .events = POLLIN };
   struct timespec ts = {
      .tv_sec = timeout_ns / 1000000000,
      .tv_nsec = timeout_ns % 1000000000,
   };

   int ret = ppoll(&pfd, 1, &ts, NULL);
   if (ret < 0)
      return (errno == EINTR) ? 0 : -1;
   if (ret == 0 || !(pfd.revents & POLLIN))
      return 0;

   struct base_csf_notification event;
   ssize_t rd;
   do {
      rd = read(dev->fd, &event, sizeof(event));
   } while (rd < 0 && errno == EINTR);

   return (rd == (ssize_t)sizeof(event)) ? 0 : -1;
}

int
kbase_kmod_csf_wait_cqs64(UNUSED struct pan_kmod_dev *dev,
                          UNUSED uint64_t addr,
                          UNUSED uint64_t target_minus_one,
                          UNUSED int64_t timeout_ns)
{
   return -1;
}

int
kbase_kmod_csf_export_cqs64_fence(UNUSED struct pan_kmod_dev *dev,
                                  UNUSED const uint64_t *addrs,
                                  UNUSED const uint64_t *targets_minus_one,
                                  UNUSED unsigned count)
{
   errno = ENOTSUP;
   return -1;
}

bool
kbase_kmod_csf_has_error(const struct pan_kmod_dev *dev)
{
   const struct kbase_kmod_dev *kbase_dev =
      container_of(dev, const struct kbase_kmod_dev, base);
   return p_atomic_read(&kbase_dev->csf_error);
}

int
kbase_kmod_csf_tiler_heap_create(struct pan_kmod_dev *dev,
                                 uint32_t chunk_size, uint32_t initial_chunks,
                                 uint32_t max_chunks,
                                 uint32_t target_in_flight,
                                 uint32_t mem_group_id,
                                 uint64_t *heap_ctx_va,
                                 uint64_t *first_chunk_va)
{
   struct kbase_kmod_dev *kbase_dev =
      container_of(dev, struct kbase_kmod_dev, base);
   unsigned layouts[2], n;
   int err = 0;

   layouts[0] = p_atomic_read(&kbase_dev->heap_init_layout);
   n = layouts[0] ? 1
                  : kbase_csf_tiler_heap_init_layouts(
                       dev->driver.version.major, dev->driver.version.minor,
                       layouts);

   for (unsigned i = 0; i < n; i++) {
      union kbase_ioctl_cs_tiler_heap_init req = {
         .in = {
            .chunk_size = chunk_size,
            .initial_chunks = initial_chunks,
            .max_chunks = max_chunks,
            .target_in_flight = MIN2(target_in_flight, UINT16_MAX),
            .group_id = mem_group_id,
         },
      };
      const unsigned long cmd = layouts[i] == 24
                                   ? KBASE_IOCTL_CS_TILER_HEAP_INIT
                                   : KBASE_IOCTL_CS_TILER_HEAP_INIT_1_13;

      if (ioctl(dev->fd, cmd, &req) == 0) {
         p_atomic_cmpxchg(&kbase_dev->heap_init_layout, 0, layouts[i]);
         *heap_ctx_va = req.out.gpu_heap_va;
         *first_chunk_va = req.out.first_chunk_va;
         return 0;
      }
      err = errno;
      if (err != EINVAL && err != ENOTTY)
         break;
   }

   mesa_loge("kbase: KBASE_IOCTL_CS_TILER_HEAP_INIT failed: %s",
             strerror(err));
   return -1;
}

void
kbase_kmod_csf_tiler_heap_destroy(struct pan_kmod_dev *dev,
                                  uint64_t heap_ctx_va)
{
   struct kbase_ioctl_cs_tiler_heap_term req = { .gpu_heap_va = heap_ctx_va };
   ioctl(dev->fd, KBASE_IOCTL_CS_TILER_HEAP_TERM, &req);
}

uint64_t
kbase_kmod_alias_create(struct pan_kmod_dev *dev, uint64_t bo_va,
                        uint64_t size, uint32_t nents)
{
   const uint64_t page_size = kbase_kmod_page_size();
   uint64_t total = size * nents;
   struct base_mem_aliasing_info ai[4];

   assert(nents >= 1 && nents <= ARRAY_SIZE(ai));
   assert(!(size % page_size) && !(bo_va % page_size));

   for (uint32_t i = 0; i < nents; i++) {
      ai[i] = (struct base_mem_aliasing_info){
         .handle = bo_va,
         .offset = 0,
         .length = size / page_size,
      };
   }

   for (unsigned attempt = 0; attempt < 16; attempt++) {
      union kbase_ioctl_mem_alias req = {
         .in = {
            .flags = BASE_MEM_PROT_GPU_RD | BASE_MEM_PROT_GPU_WR |
                     BASE_MEM_PROT_CPU_RD,
            .stride = size / page_size,
            .nents = nents,
            .aliasing_info = (uintptr_t)ai,
         },
      };

      if (ioctl(dev->fd, KBASE_IOCTL_MEM_ALIAS, &req))
         return 0;

      void *ptr =
         mmap(NULL, total, PROT_READ, MAP_SHARED, dev->fd, req.out.gpu_va);
      if (ptr == MAP_FAILED) {
         struct kbase_ioctl_mem_free free_req = { .gpu_addr = req.out.gpu_va };
         ioctl(dev->fd, KBASE_IOCTL_MEM_FREE, &free_req);
         return 0;
      }

      uint64_t va = (uintptr_t)ptr;
      if ((va >> 32) == ((va + total - 1) >> 32))
         return va;

      munmap(ptr, total);
   }

   return 0;
}

void
kbase_kmod_alias_destroy(UNUSED struct pan_kmod_dev *dev, uint64_t va,
                         uint64_t size, uint32_t nents)
{
   munmap((void *)(uintptr_t)va, size * nents);
}

int
kbase_kmod_bo_set_evictable(struct pan_kmod_bo *bo, bool evictable)
{
   struct kbase_kmod_bo *kbase_bo =
      container_of(bo, struct kbase_kmod_bo, base);

   if (kbase_bo->dmabuf_fd >= 0 ||
       (bo->flags & PAN_KMOD_BO_FLAG_ALLOC_ON_FAULT))
      return -EINVAL;

   struct kbase_ioctl_mem_flags_change req = {
      .gpu_va = kbase_bo->gpu_va,
      .flags = evictable ? BASE_MEM_DONT_NEED : 0,
      .mask = BASE_MEM_DONT_NEED,
   };
   int ret = ioctl(bo->dev->fd, KBASE_IOCTL_MEM_FLAGS_CHANGE, &req);

   if (evictable)
      return ret ? -errno : 0;

   struct kbase_ioctl_mem_commit commit = {
      .gpu_addr = kbase_bo->gpu_va,
      .pages = DIV_ROUND_UP(bo->size, kbase_kmod_page_size()),
   };

   return ioctl(bo->dev->fd, KBASE_IOCTL_MEM_COMMIT, &commit) ? -errno : 0;
}

/* -------------------------------------------------------------------------
 * JM atom stride probing (Mali-G52 Bifrost)
 * ---------------------------------------------------------------------- */

static unsigned
kbase_probe_atom_stride(int fd)
{
   STATIC_ASSERT(sizeof(struct base_jd_atom) == 64);
   STATIC_ASSERT(sizeof(struct base_jd_event_v2) == 24);

   struct {
      __u64 seq_nr;
      struct base_jd_atom atom;
   } probe = {
      .atom = {
         .udata = { .blob = { 0x6d616c6973783270ull, 0x61746f6d2d70726full } },
         .atom_number = 255,
      },
   };
   STATIC_ASSERT(sizeof(probe) == 72);
   struct kbase_ioctl_job_submit sub = {
      .addr = (uintptr_t)&probe,
      .nr_atoms = 1,
      .stride = sizeof(probe),
   };

   if (ioctl(fd, KBASE_IOCTL_JOB_SUBMIT, &sub) < 0) {
      if (errno == EINVAL) {
         mesa_logi("kbase: stock JM atom layout (stride 72 refused), stride 56");
         return 56;
      }
      mesa_logw("kbase: JM atom layout probe failed (%s), default stride 64",
                strerror(errno));
      return 64;
   }

   struct base_jd_event_v2 ev = { 0 };
   struct pollfd pfd = { .fd = fd, .events = POLLIN };
   int ret;
   do {
      ret = poll(&pfd, 1, 1000);
   } while (ret < 0 && errno == EINTR);
   if (ret > 0 && (pfd.revents & POLLIN)) {
      while (read(fd, &ev, sizeof(ev)) < 0 && errno == EINTR)
         ;
   }

   return 64;
}

static bool
kbase_try_atom_stride(int fd, unsigned stride, bool seq_nr)
{
   struct {
      __u64 seq_nr;
      struct base_jd_atom atom;
   } w = { .atom = { .atom_number = 255 } };
   struct kbase_ioctl_job_submit sub = {
      .addr = seq_nr ? (uintptr_t)&w : (uintptr_t)&w.atom,
      .nr_atoms = 1,
      .stride = stride,
   };

   if (ioctl(fd, KBASE_IOCTL_JOB_SUBMIT, &sub) < 0)
      return errno != EINVAL;

   struct base_jd_event_v2 ev;
   struct pollfd pfd = { .fd = fd, .events = POLLIN };
   int ret;
   do {
      ret = poll(&pfd, 1, 1000);
   } while (ret < 0 && errno == EINTR);
   if (ret > 0 && (pfd.revents & POLLIN)) {
      while (read(fd, &ev, sizeof(ev)) < 0 && errno == EINTR)
         ;
   }
   return true;
}

static unsigned
kbase_check_bifrost_atom_stride(int fd, bool *seq_nr)
{
   *seq_nr = false;
   if (kbase_try_atom_stride(fd, 56, false)) {
      mesa_logi("kbase: G52 JM atom stride 56 (base_jd_atom_v2)");
      return 56;
   }
   if (kbase_try_atom_stride(fd, 64, true)) {
      *seq_nr = true;
      mesa_logi("kbase: G52 JM atom stride 64 (seq_nr + base_jd_atom_v2)");
      return 64;
   }
   if (kbase_try_atom_stride(fd, 48, false)) {
      mesa_logi("kbase: G52 JM atom stride 48 (legacy base_jd_atom_v2)");
      return 48;
   }
   mesa_logw("kbase: G52 JM atom strides 56, 64 and 48 refused, keeping 56");
   return 56;
}

static void
kbase_jm_warmup(void)
{
   static simple_mtx_t lock = SIMPLE_MTX_INITIALIZER;
   static bool done;

   const char *env = getenv("PANVK_KBASE_JM_WARMUP");
   const int mode = (env && env[0]) ? atoi(env) : 0;
   const char *ms_env = getenv("PANVK_KBASE_JM_WARMUP_MS");
   int ms = (ms_env && ms_env[0]) ? atoi(ms_env) : 2000;
   if (ms < 0 || ms > 10000)
      ms = 2000;

   if (mode == 0 || ms == 0)
      return;

   const bool once = mode != 2;
   if (once)
      simple_mtx_lock(&lock);
   if (once && done) {
      simple_mtx_unlock(&lock);
      return;
   }

   struct timespec warmup_ts = {
      .tv_sec = ms / 1000,
      .tv_nsec = (long)(ms % 1000) * 1000000l,
   };
   while (nanosleep(&warmup_ts, &warmup_ts) && errno == EINTR)
      ;

   if (once) {
      done = true;
      simple_mtx_unlock(&lock);
   }
}

static struct pan_kmod_dev *
kbase_kmod_dev_create(int fd, uint32_t flags,
                      UNUSED const struct pan_kmod_driver *drv_info,
                      const struct pan_kmod_allocator *allocator)
{
   struct kbase_ioctl_version_check ver = { 0 };
   bool is_csf = false;

   if (ioctl(fd, KBASE_IOCTL_VERSION_CHECK_JM, &ver) == 0) {
      is_csf = false;
      if (ver.major < 11) {
         mesa_loge("kbase: legacy JM driver version %d.%d not supported "
                   "(need >= 11.0)", ver.major, ver.minor);
         return NULL;
      }
   } else if (ioctl(fd, KBASE_IOCTL_VERSION_CHECK_CSF, &ver) == 0) {
      is_csf = true;
   } else {
      mesa_logd("kbase: version handshake rejected: %s", strerror(errno));
      return NULL;
   }

   mesa_logi("kbase: %s driver on Tiger T618, uAPI %d.%d, page_size=%u",
             is_csf ? "CSF" : "JM", ver.major, ver.minor,
             (unsigned)kbase_kmod_page_size());

   struct kbase_ioctl_set_flags set_flags = { .create_flags = 0 };
   if (ioctl(fd, KBASE_IOCTL_SET_FLAGS, &set_flags)) {
      mesa_loge("kbase: KBASE_IOCTL_SET_FLAGS failed: %s", strerror(errno));
      return NULL;
   }

   unsigned atom_stride = 0;
   if (!is_csf) {
      atom_stride = kbase_probe_atom_stride(fd);
      kbase_jm_warmup();
   }

   void *tracking_page = mmap(NULL, 4096, PROT_NONE, MAP_SHARED, fd,
                              KBASE_MMAP_HANDLE(BASE_MEM_MAP_TRACKING_HANDLE));
   if (tracking_page == MAP_FAILED) {
      mesa_loge("kbase: mmap(BASE_MEM_MAP_TRACKING_HANDLE) failed: %s",
                strerror(errno));
      return NULL;
   }

   size_t props_size = 0;
   uint8_t *props_buf = kbase_get_gpuprops(fd, &props_size);
   if (!props_buf) {
      mesa_loge("kbase: failed to read GPU properties");
      goto err_unmap_tracking;
   }

   struct kbase_ioctl_mem_exec_init exec_init = {
      .va_pages = (4ull << 30) / kbase_kmod_page_size(),
   };
   if (ioctl(fd, KBASE_IOCTL_MEM_EXEC_INIT, &exec_init)) {
      if (errno != EPERM && errno != EINVAL)
         mesa_logw("kbase: KBASE_IOCTL_MEM_EXEC_INIT failed: %s",
                   strerror(errno));
   }

   /* Bifrost (arch < 9) JM: tiler heap is a SAME_VA GROW_ON_GPF BO; skip
    * MEM_JIT_INIT on Mali-G52 JM. */
   uint64_t raw_id = kbase_gpuprop_get(props_buf, props_size,
                                       KBASE_GPUPROP_RAW_GPU_ID, 0);
   if (!raw_id)
      raw_id = kbase_gpuprop_get(props_buf, props_size,
                                 KBASE_GPUPROP_PRODUCT_ID, 0) << 16;

   if (!is_csf && raw_id && pan_arch(raw_id & 0xffffffffu) < 9) {
      mesa_logi("kbase: Bifrost v%u JM, skipping KBASE_IOCTL_MEM_JIT_INIT",
                pan_arch(raw_id & 0xffffffffu));
   } else {
      struct kbase_ioctl_mem_jit_init jit_init = {
         .va_pages = (128ull << 30) / kbase_kmod_page_size(),
         .max_allocations = 255,
         .phys_pages = (128ull << 30) / kbase_kmod_page_size(),
      };
      if (ioctl(fd, KBASE_IOCTL_MEM_JIT_INIT, &jit_init))
         mesa_logw("kbase: KBASE_IOCTL_MEM_JIT_INIT failed: %s",
                   strerror(errno));
   }

   bool atom_seq_nr = false;
   if (!is_csf && atom_stride == 56 && raw_id &&
       pan_arch(raw_id & 0xffffffffu) < 9)
      atom_stride = kbase_check_bifrost_atom_stride(fd, &atom_seq_nr);

   struct kbase_kmod_dev *kbase_dev =
      pan_kmod_alloc(allocator, sizeof(*kbase_dev));
   if (!kbase_dev) {
      free(props_buf);
      goto err_unmap_tracking;
   }

   struct pan_kmod_driver kbase_drv = {
      .version = { .major = ver.major, .minor = ver.minor },
   };

   const char *user_cache_sync = getenv("PANVK_KBASE_USER_CACHE_SYNC");
   if (user_cache_sync && !strcmp(user_cache_sync, "0"))
      flags |= PAN_KMOD_DEV_FLAG_MMAP_SYNC_THROUGH_KERNEL;

   pan_kmod_dev_init(&kbase_dev->base, fd, flags, &kbase_drv,
                     &kbase_kmod_ops, allocator);

   kbase_dev->is_csf = is_csf;
   kbase_dev->tracking_page = tracking_page;
   kbase_dev->next_handle = 1;
   kbase_dev->dma_heap_fd = -1;
   kbase_dev->dma_heap_uncached_fd = -1;
   kbase_dev->kcpu.fence_fd = -1;
   simple_mtx_init(&kbase_dev->kcpu.lock, mtx_plain);
   simple_mtx_init(&kbase_dev->kcpu_export.lock, mtx_plain);
   simple_mtx_init(&kbase_dev->nc_lock, mtx_plain);
   list_inithead(&kbase_dev->nc_bos);
   if (!is_csf) {
      kbase_dev->atom_stride = atom_stride;
      kbase_dev->atom_seq_nr = atom_seq_nr;
      simple_mtx_init(&kbase_dev->atoms_lock, mtx_plain);
      simple_mtx_init(&kbase_dev->atoms_read_lock, mtx_plain);
   }

   if (is_csf && kbase_query_csif_info(fd, &kbase_dev->csif_info)) {
      free(props_buf);
      munmap(tracking_page, 4096);
      kbase_dev->base.flags &= ~PAN_KMOD_DEV_FLAG_OWNS_FD;
      pan_kmod_dev_cleanup(&kbase_dev->base);
      simple_mtx_destroy(&kbase_dev->kcpu.lock);
      pan_kmod_free(allocator, kbase_dev);
      return NULL;
   }

   if (is_csf) {
      kbase_dev->user_reg_page =
         mmap(NULL, 4096, PROT_READ, MAP_SHARED, fd,
              KBASE_MMAP_HANDLE(BASEP_MEM_CSF_USER_REG_PAGE_HANDLE));
      if (kbase_dev->user_reg_page == MAP_FAILED)
         kbase_dev->user_reg_page = NULL;
   }

   kbase_dev_query_props(kbase_dev, props_buf, props_size);
   free(props_buf);
   kbase_calibrate_timestamp_frequency(fd, is_csf, &kbase_dev->base.props);

   /* 1. dma-heap system */
   const char *dma_heap = getenv("PANVK_KBASE_DMA_HEAP");
   if (!dma_heap || !dma_heap[0])
      dma_heap = "/dev/dma_heap/system";

   kbase_dev->dma_heap_fd = open(dma_heap, O_RDONLY | O_CLOEXEC);

   /* 2. ION fallback for Tiger T618 / Android kernels */
   if (kbase_dev->dma_heap_fd < 0) {
      int ion = open("/dev/ion", O_RDONLY | O_CLOEXEC);
      if (ion >= 0) {
         struct kbase_ion_heap_data heaps[16] = { 0 };
         struct kbase_ion_heap_query q = {
            .cnt = ARRAY_SIZE(heaps),
            .heaps = (uintptr_t)heaps,
         };
         if (!ioctl(ion, KBASE_ION_IOC_HEAP_QUERY, &q)) {
            uint32_t fallback_mask = 0;
            for (uint32_t i = 0; i < q.cnt && i < ARRAY_SIZE(heaps); i++) {
               if (heaps[i].type == 0 /* ION_HEAP_TYPE_SYSTEM */) {
                  kbase_dev->ion_heap_mask |= (1u << heaps[i].heap_id);
               } else if (!fallback_mask && heaps[i].name[0]) {
                  fallback_mask = (1u << heaps[i].heap_id);
               }
            }
            if (!kbase_dev->ion_heap_mask)
               kbase_dev->ion_heap_mask = fallback_mask;
         }
         if (kbase_dev->ion_heap_mask) {
            kbase_dev->dma_heap_fd = ion;
            kbase_dev->heap_is_ion = true;
            mesa_logi("kbase: using ION heap mask 0x%x on Tiger T618",
                      kbase_dev->ion_heap_mask);
         } else {
            close(ion);
         }
      }
   }

   if (!kbase_dev->base.props.gpu_id) {
      mesa_loge("kbase: failed to determine GPU ID from properties");
      if (kbase_dev->dma_heap_fd >= 0)
         close(kbase_dev->dma_heap_fd);
      munmap(tracking_page, 4096);
      kbase_dev->base.flags &= ~PAN_KMOD_DEV_FLAG_OWNS_FD;
      pan_kmod_dev_cleanup(&kbase_dev->base);
      simple_mtx_destroy(&kbase_dev->kcpu.lock);
      if (!is_csf) {
         simple_mtx_destroy(&kbase_dev->atoms_read_lock);
         simple_mtx_destroy(&kbase_dev->atoms_lock);
      }
      pan_kmod_free(allocator, kbase_dev);
      return NULL;
   }

   return &kbase_dev->base;

err_unmap_tracking:
   munmap(tracking_page, 4096);
   return NULL;
}

static void
kbase_kmod_dev_destroy(struct pan_kmod_dev *dev)
{
   struct kbase_kmod_dev *kbase_dev =
      container_of(dev, struct kbase_kmod_dev, base);

   simple_mtx_lock(&kbase_dev->kcpu.lock);
   if (kbase_dev->kcpu.fence_fd >= 0)
      close(kbase_dev->kcpu.fence_fd);
   if (kbase_dev->kcpu.valid) {
      struct kbase_ioctl_kcpu_queue_delete delete = { .id = kbase_dev->kcpu.id };
      ioctl(dev->fd, KBASE_IOCTL_KCPU_QUEUE_DELETE, &delete);
   }
   simple_mtx_unlock(&kbase_dev->kcpu.lock);
   simple_mtx_destroy(&kbase_dev->kcpu.lock);

   if (kbase_dev->kcpu_export.valid) {
      struct kbase_ioctl_kcpu_queue_delete delete = {
         .id = kbase_dev->kcpu_export.id,
      };
      ioctl(dev->fd, KBASE_IOCTL_KCPU_QUEUE_DELETE, &delete);
   }
   simple_mtx_destroy(&kbase_dev->kcpu_export.lock);
   simple_mtx_destroy(&kbase_dev->nc_lock);

   if (!kbase_dev->is_csf) {
      simple_mtx_destroy(&kbase_dev->atoms_read_lock);
      simple_mtx_destroy(&kbase_dev->atoms_lock);
   }

   if (kbase_dev->user_reg_page)
      munmap(kbase_dev->user_reg_page, 4096);

   if (kbase_dev->tracking_page)
      munmap(kbase_dev->tracking_page, 4096);

   if (kbase_dev->dma_heap_fd >= 0)
      close(kbase_dev->dma_heap_fd);
   if (kbase_dev->dma_heap_uncached_fd >= 0)
      close(kbase_dev->dma_heap_uncached_fd);

   pan_kmod_dev_cleanup(dev);
   pan_kmod_free(dev->allocator, kbase_dev);
}

/* -------------------------------------------------------------------------
 * VA range query
 * ---------------------------------------------------------------------- */

#define KBASE_KMOD_VA_RESERVE 0x2000000ull

static struct pan_kmod_va_range
kbase_kmod_dev_query_user_va_range(const struct pan_kmod_dev *dev)
{
   uint8_t va_bits = MMU_FEATURES_VA_BITS(dev->props.mmu_features);
   if (va_bits < 32)
      va_bits = 32;

   uint64_t end = va_bits == 32 ? (1ull << 32) : (1ull << (va_bits - 1));

   return (struct pan_kmod_va_range){
      .start = KBASE_KMOD_VA_RESERVE,
      .size  = end - KBASE_KMOD_VA_RESERVE,
   };
}

/* -------------------------------------------------------------------------
 * Buffer object allocation / import / free
 * ---------------------------------------------------------------------- */

static uint64_t
to_kbase_mem_flags(uint32_t kmod_flags)
{
   uint64_t flags = BASE_MEM_PROT_GPU_RD | BASE_MEM_PROT_GPU_WR |
                    BASE_MEM_PROT_CPU_RD | BASE_MEM_PROT_CPU_WR |
                    BASE_MEM_COHERENT_LOCAL;

   if (kmod_flags & PAN_KMOD_BO_FLAG_EXECUTABLE) {
      flags |= BASE_MEM_PROT_GPU_EX;
      flags &= ~BASE_MEM_PROT_GPU_WR;
   } else {
      flags |= BASE_MEM_SAME_VA;
   }

   if (kmod_flags & PAN_KMOD_BO_FLAG_GPU_UNCACHED)
      flags |= BASE_MEM_UNCACHED_GPU;

   if (kmod_flags & PAN_KMOD_BO_FLAG_WB_MMAP)
      flags |= BASE_MEM_CACHED_CPU;

   if (kmod_flags & PAN_KMOD_BO_FLAG_IO_COHERENT)
      flags |= BASE_MEM_COHERENT_SYSTEM;

   if (kmod_flags & PAN_KMOD_BO_FLAG_ALLOC_ON_FAULT)
      flags |= BASE_MEM_GROW_ON_GPF;

   if (kmod_flags & PAN_KMOD_BO_FLAG_CSF_EVENT) {
      flags |= BASE_MEM_CSF_EVENT;
      flags &= ~BASE_MEM_COHERENT_LOCAL;
   }

   return flags;
}

struct pan_kmod_bo *
kbase_kmod_bo_import_host(struct pan_kmod_dev *dev, void *host_ptr,
                          uint64_t size)
{
   struct kbase_kmod_dev *kbase_dev =
      container_of(dev, struct kbase_kmod_dev, base);
   const uint64_t page_size = kbase_kmod_page_size();

   if (kbase_dev->is_csf) {
      errno = ENOTSUP;
      return NULL;
   }

   struct kbase_kmod_bo *kbase_bo = pan_kmod_dev_alloc(dev, sizeof(*kbase_bo));
   if (!kbase_bo)
      return NULL;
   kbase_bo->dmabuf_fd = -1;

   struct {
      uint64_t ptr;
      uint64_t length;
   } user_buf = { (uintptr_t)host_ptr, size };

   union kbase_ioctl_mem_import req = {
      .in = {
         .flags = BASE_MEM_PROT_CPU_RD | BASE_MEM_PROT_CPU_WR |
                  BASE_MEM_PROT_GPU_RD | BASE_MEM_PROT_GPU_WR,
         .phandle = (uintptr_t)&user_buf,
         .type = BASE_MEM_IMPORT_TYPE_USER_BUFFER,
      },
   };

   if (ioctl(dev->fd, KBASE_IOCTL_MEM_IMPORT, &req)) {
      mesa_loge("kbase: host memory import failed: %s", strerror(errno));
      pan_kmod_dev_free(dev, kbase_bo);
      return NULL;
   }

   const uint64_t bo_size = req.out.va_pages * page_size;
   kbase_bo->same_va =
      (req.out.flags & (BASE_MEM_SAME_VA | BASE_MEM_NEED_MMAP)) != 0;
   kbase_bo->cpu_gpu_coherent =
      (req.out.flags & BASE_MEM_COHERENT_SYSTEM) != 0;

   if (kbase_bo->same_va) {
      kbase_bo->gpu_mapping = mmap(NULL, bo_size, PROT_READ | PROT_WRITE,
                                   MAP_SHARED, dev->fd, req.out.gpu_va);
      if (kbase_bo->gpu_mapping == MAP_FAILED) {
         struct kbase_ioctl_mem_free free_req = { .gpu_addr = req.out.gpu_va };
         ioctl(dev->fd, KBASE_IOCTL_MEM_FREE, &free_req);
         pan_kmod_dev_free(dev, kbase_bo);
         return NULL;
      }
      kbase_bo->gpu_va = (uintptr_t)kbase_bo->gpu_mapping;
   } else {
      kbase_bo->gpu_va = req.out.gpu_va;
   }

   kbase_bo->cpu_ptr = host_ptr;
   kbase_bo->owns_cpu_mapping = false;

   uint32_t handle = p_atomic_inc_return(&kbase_dev->next_handle);
   pan_kmod_bo_init(&kbase_bo->base, dev, NULL, bo_size,
                    PAN_KMOD_BO_FLAG_IMPORTED, handle);
   return &kbase_bo->base;
}

static struct pan_kmod_bo *
kbase_kmod_import_dmabuf(struct pan_kmod_dev *dev,
                         struct pan_kmod_vm *exclusive_vm, int fd,
                         uint64_t size, uint32_t kmod_flags,
                         bool external_import)
{
   struct kbase_kmod_dev *kbase_dev =
      container_of(dev, struct kbase_kmod_dev, base);
   const uint64_t page_size = kbase_kmod_page_size();
   struct kbase_kmod_bo *kbase_bo = pan_kmod_dev_alloc(dev, sizeof(*kbase_bo));
   if (!kbase_bo)
      return NULL;

   kbase_bo->dmabuf_fd = fcntl(fd, F_DUPFD_CLOEXEC, 3);
   if (kbase_bo->dmabuf_fd < 0) {
      pan_kmod_dev_free(dev, kbase_bo);
      return NULL;
   }

   uint64_t import_flags =
      BASE_MEM_PROT_CPU_RD | BASE_MEM_PROT_CPU_WR |
      BASE_MEM_PROT_GPU_RD | BASE_MEM_PROT_GPU_WR |
      BASE_MEM_IMPORT_SHARED | BASE_MEM_COHERENT_SYSTEM;

   if (kmod_flags & PAN_KMOD_BO_FLAG_GPU_UNCACHED)
      import_flags |= BASE_MEM_UNCACHED_GPU;
   if (kmod_flags & PAN_KMOD_BO_FLAG_WB_MMAP)
      import_flags |= BASE_MEM_CACHED_CPU;

   const char *clear_env = getenv("PANVK_KBASE_IMPORT_CLEAR");
   const char *set_env = getenv("PANVK_KBASE_IMPORT_SET");
   if (clear_env && clear_env[0])
      import_flags &= ~strtoull(clear_env, NULL, 0);
   if (set_env && set_env[0])
      import_flags |= strtoull(set_env, NULL, 0);

   int import_fd = kbase_bo->dmabuf_fd;
   union kbase_ioctl_mem_import req = {
      .in = {
         .flags = import_flags,
         .phandle = (uintptr_t)&import_fd,
         .type = BASE_MEM_IMPORT_TYPE_UMM,
      },
   };

   if (ioctl(dev->fd, KBASE_IOCTL_MEM_IMPORT, &req)) {
      mesa_loge("kbase: KBASE_IOCTL_MEM_IMPORT failed: %s", strerror(errno));
      goto err_close_dmabuf;
   }

   const uint64_t bo_size = req.out.va_pages * page_size;
   kbase_bo->same_va =
      (req.out.flags & (BASE_MEM_SAME_VA | BASE_MEM_NEED_MMAP)) != 0;
   kbase_bo->cpu_gpu_coherent =
      (req.out.flags & BASE_MEM_COHERENT_SYSTEM) != 0;

   kbase_bo->gpu_mapping =
      mmap(NULL, bo_size, PROT_READ | PROT_WRITE, MAP_SHARED, dev->fd,
           req.out.gpu_va);
   if (kbase_bo->gpu_mapping == MAP_FAILED) {
      kbase_bo->gpu_mapping = NULL;
      struct kbase_ioctl_mem_free free_req = { .gpu_addr = req.out.gpu_va };
      ioctl(dev->fd, KBASE_IOCTL_MEM_FREE, &free_req);
      goto err_close_dmabuf;
   }

   if (!(kmod_flags & PAN_KMOD_BO_FLAG_NO_MMAP)) {
      kbase_bo->cpu_ptr =
         mmap(NULL, bo_size, PROT_READ | PROT_WRITE, MAP_SHARED,
              kbase_bo->dmabuf_fd, 0);
      if (kbase_bo->cpu_ptr == MAP_FAILED) {
         kbase_bo->cpu_ptr = NULL;
         goto err_unmap_gpu;
      }
      kbase_bo->owns_cpu_mapping = true;
   }

   kbase_bo->gpu_va = (uintptr_t)kbase_bo->gpu_mapping;
   uint32_t handle = p_atomic_inc_return(&kbase_dev->next_handle);
   uint32_t flags = kmod_flags;
   if (external_import)
      flags |= PAN_KMOD_BO_FLAG_IMPORTED;

   pan_kmod_bo_init(&kbase_bo->base, dev, exclusive_vm, bo_size, flags,
                    handle);

   /* Default to cleaning non-coherent CPU-mapped dma-buf imports on G52
    * unless explicitly disabled via PANVK_KBASE_IMPORT_SYNC=0. */
   const unsigned bo_arch = pan_arch(dev->props.gpu_id);
   if ((kbase_dev->is_csf || bo_arch <= 9) &&
       !kbase_bo->cpu_gpu_coherent && kbase_bo->cpu_ptr &&
       !(kmod_flags & PAN_KMOD_BO_FLAG_WB_MMAP) &&
       debug_get_bool_option("PANVK_KBASE_IMPORT_SYNC", true)) {
      mesa_logw_once("kbase: G52 dma-buf imports not CPU-coherent; syncing "
                     "before submit (PANVK_KBASE_IMPORT_SYNC=0 disables)");
      simple_mtx_lock(&kbase_dev->nc_lock);
      list_addtail(&kbase_bo->nc_link, &kbase_dev->nc_bos);
      kbase_bo->nc_listed = true;
      simple_mtx_unlock(&kbase_dev->nc_lock);
   }

   return &kbase_bo->base;

err_unmap_gpu:
   munmap(kbase_bo->gpu_mapping, bo_size);
   if (!kbase_bo->same_va) {
      struct kbase_ioctl_mem_free free_req = { .gpu_addr = req.out.gpu_va };
      ioctl(dev->fd, KBASE_IOCTL_MEM_FREE, &free_req);
   }
err_close_dmabuf:
   close(kbase_bo->dmabuf_fd);
   pan_kmod_dev_free(dev, kbase_bo);
   return NULL;
}

static struct pan_kmod_bo *
kbase_kmod_bo_alloc_dmabuf(struct pan_kmod_dev *dev, uint64_t size,
                           uint32_t kmod_flags)
{
   struct kbase_kmod_dev *kbase_dev =
      container_of(dev, struct kbase_kmod_dev, base);
   const uint64_t page_size = kbase_kmod_page_size();
   struct dma_heap_allocation_data alloc = {
      .len = ALIGN_POT(size, page_size),
      .fd_flags = O_RDWR | O_CLOEXEC,
   };

   if (kbase_dev->heap_is_ion) {
      struct kbase_ion_alloc ia = {
         .len = alloc.len,
         .heap_id_mask = kbase_dev->ion_heap_mask,
         .flags = 1,
      };
      if (ioctl(kbase_dev->dma_heap_fd, KBASE_ION_IOC_ALLOC, &ia)) {
         mesa_loge("kbase: ION_IOC_ALLOC failed: %s", strerror(errno));
         return NULL;
      }
      alloc.fd = ia.fd;
   } else if (ioctl(kbase_dev->dma_heap_fd, DMA_HEAP_IOCTL_ALLOC, &alloc)) {
      mesa_loge("kbase: DMA_HEAP_IOCTL_ALLOC failed: %s", strerror(errno));
      return NULL;
   }

   struct pan_kmod_bo *bo = kbase_kmod_import_dmabuf(
      dev, NULL, alloc.fd, alloc.len, kmod_flags, false);
   close(alloc.fd);
   return bo;
}

static struct pan_kmod_bo *
kbase_kmod_bo_alloc_ahb(struct pan_kmod_dev *dev, uint64_t size,
                        uint32_t kmod_flags)
{
#ifdef __ANDROID__
   struct ahb_desc {
      uint32_t width, height, layers, format;
      uint64_t usage;
      uint32_t stride, rfu0;
      uint64_t rfu1;
   };
   struct native_handle {
      int version, num_fds, num_ints, data[];
   };
   void *lib = dlopen("libnativewindow.so", RTLD_NOW | RTLD_LOCAL);
   int (*ahb_alloc)(const struct ahb_desc *, void **) =
      lib ? dlsym(lib, "AHardwareBuffer_allocate") : NULL;
   void (*ahb_release)(void *) =
      lib ? dlsym(lib, "AHardwareBuffer_release") : NULL;
   const struct native_handle *(*ahb_handle)(const void *) =
      lib ? dlsym(lib, "AHardwareBuffer_getNativeHandle") : NULL;

   if (!ahb_alloc || !ahb_release || !ahb_handle)
      return NULL;

   const uint64_t len = ALIGN_POT(size, kbase_kmod_page_size());
   if (len > UINT32_MAX)
      return NULL;

   const uint64_t cpu = (kmod_flags & PAN_KMOD_BO_FLAG_WB_MMAP)
                           ? 0x33
                           : 0x22;
   struct ahb_desc desc = {
      .width = len,
      .height = 1,
      .layers = 1,
      .format = 0x21,
      .usage = cpu | (1ull << 24),
   };
   void *ahb = NULL;

   if (ahb_alloc(&desc, &ahb)) {
      desc.usage = cpu;
      if (ahb_alloc(&desc, &ahb))
         return NULL;
   }

   const struct native_handle *h = ahb_handle(ahb);
   struct pan_kmod_bo *bo = NULL;
   for (int i = 0; h && i < h->num_fds && !bo; i++) {
      char path[32], link[32] = "";
      snprintf(path, sizeof(path), "/proc/self/fd/%d", h->data[i]);
      if (readlink(path, link, sizeof(link) - 1) > 0 &&
          (!strncmp(link, "/dmabuf:", 8) ||
           !strcmp(link, "anon_inode:dmabuf")))
         bo = kbase_kmod_import_dmabuf(dev, NULL, h->data[i], len,
                                       kmod_flags, false);
   }
   ahb_release(ahb);
   return bo;
#else
   return NULL;
#endif
}

static struct pan_kmod_bo *
kbase_kmod_bo_alloc(struct pan_kmod_dev *dev,
                    struct pan_kmod_vm *exclusive_vm, uint64_t size,
                    uint32_t kmod_flags)
{
   struct kbase_kmod_dev *kbase_dev =
      container_of(dev, struct kbase_kmod_dev, base);

   if (!exclusive_vm &&
       !(kmod_flags & (PAN_KMOD_BO_FLAG_EXECUTABLE |
                       PAN_KMOD_BO_FLAG_ALLOC_ON_FAULT |
                       PAN_KMOD_BO_FLAG_CSF_EVENT))) {
      if (kbase_dev->dma_heap_fd >= 0)
         return kbase_kmod_bo_alloc_dmabuf(dev, size, kmod_flags);
      struct pan_kmod_bo *bo = kbase_kmod_bo_alloc_ahb(dev, size, kmod_flags);
      if (bo)
         return bo;
   }

   const uint64_t page_size = kbase_kmod_page_size();
   uint64_t va_pages = (size + page_size - 1) / page_size;

   struct kbase_kmod_bo *kbase_bo = pan_kmod_dev_alloc(dev, sizeof(*kbase_bo));
   if (!kbase_bo)
      return NULL;
   kbase_bo->dmabuf_fd = -1;
   kbase_bo->owns_cpu_mapping = true;

   uint64_t commit_pages = va_pages;
   uint64_t extension = 0;
   uint64_t alloc_flags = to_kbase_mem_flags(kmod_flags);
   uint64_t alloc_gpu_va = 0;

   if (kmod_flags & PAN_KMOD_BO_FLAG_ALLOC_ON_FAULT) {
      extension = (2 * 1024 * 1024) / page_size;
      commit_pages = (kmod_flags & PAN_KMOD_BO_FLAG_NO_MMAP)
                        ? 0
                        : MIN2(extension, va_pages);

      if (!kbase_dev->is_csf && pan_arch(dev->props.gpu_id) < 9 &&
          (kmod_flags & PAN_KMOD_BO_FLAG_NO_MMAP)) {
         commit_pages = MIN2((1024 * 1024) / page_size, va_pages);

         static int small_step = -1;
         if (small_step < 0) {
            const char *e = getenv("PANVK_V7_GROW_STEP");
            small_step = !(e && !strcmp(e, "0"));
         }
         const uint64_t big_pages = (64ull * 1024 * 1024) / page_size;
         if (small_step && va_pages < big_pages) {
            const uint64_t step =
               CLAMP(va_pages / 64, (64 * 1024) / page_size,
                     (1024 * 1024) / page_size);
            extension = step;
            commit_pages = MIN2(step, va_pages);
         }
      }
   }

   union kbase_ioctl_mem_alloc req = {
      .in = {
         .va_pages = va_pages,
         .commit_pages = commit_pages,
         .extension = extension,
         .flags = alloc_flags,
      },
   };

   if (ioctl(dev->fd, KBASE_IOCTL_MEM_ALLOC, &req)) {
      mesa_loge("kbase: KBASE_IOCTL_MEM_ALLOC failed: %s", strerror(errno));
      pan_kmod_dev_free(dev, kbase_bo);
      return NULL;
   }

   alloc_flags = req.out.flags;
   alloc_gpu_va = req.out.gpu_va;

   kbase_bo->same_va = (alloc_flags & BASE_MEM_SAME_VA) != 0;
   kbase_bo->cpu_gpu_coherent =
      (alloc_flags & BASE_MEM_COHERENT_SYSTEM) != 0;

   void *cpu_ptr = mmap(NULL, va_pages * page_size, PROT_READ | PROT_WRITE,
                        MAP_SHARED, dev->fd, alloc_gpu_va);
   if (cpu_ptr == MAP_FAILED) {
      struct kbase_ioctl_mem_free free_req = { .gpu_addr = alloc_gpu_va };
      ioctl(dev->fd, KBASE_IOCTL_MEM_FREE, &free_req);
      pan_kmod_dev_free(dev, kbase_bo);
      return NULL;
   }

   kbase_bo->cpu_ptr = cpu_ptr;
   kbase_bo->gpu_mapping = cpu_ptr;
   kbase_bo->gpu_va = kbase_bo->same_va ? (uintptr_t)cpu_ptr : alloc_gpu_va;

   if (commit_pages && !(kmod_flags & PAN_KMOD_BO_FLAG_NO_ZERO)) {
      memset(cpu_ptr, 0, commit_pages * page_size);
      if ((alloc_flags & BASE_MEM_CACHED_CPU) && !kbase_bo->cpu_gpu_coherent) {
         struct kbase_ioctl_mem_sync sync_req = {
            .handle = kbase_bo->gpu_va,
            .user_addr = (uintptr_t)cpu_ptr,
            .size = commit_pages * page_size,
            .type = BASE_SYNCSET_OP_MSYNC,
         };
         if (pan_kmod_ioctl(dev->fd, KBASE_IOCTL_MEM_SYNC, &sync_req))
            mesa_loge("kbase: KBASE_IOCTL_MEM_SYNC failed: %s",
                      strerror(errno));
      }
   }

   uint32_t handle = p_atomic_inc_return(&kbase_dev->next_handle);
   pan_kmod_bo_init(&kbase_bo->base, dev, exclusive_vm,
                    va_pages * page_size, kmod_flags, handle);
   return &kbase_bo->base;
}

static void
kbase_kmod_bo_free(struct pan_kmod_bo *bo)
{
   struct kbase_kmod_bo *kbase_bo =
      container_of(bo, struct kbase_kmod_bo, base);
   struct kbase_kmod_dev *kbase_dev =
      container_of(bo->dev, struct kbase_kmod_dev, base);

   if (kbase_bo->nc_listed) {
      simple_mtx_lock(&kbase_dev->nc_lock);
      list_del(&kbase_bo->nc_link);
      simple_mtx_unlock(&kbase_dev->nc_lock);
   }

   pan_kmod_bo_cleanup(bo);

   if (kbase_bo->owns_cpu_mapping && kbase_bo->cpu_ptr &&
       kbase_bo->cpu_ptr != kbase_bo->gpu_mapping)
      munmap(kbase_bo->cpu_ptr, bo->size);

   if (kbase_bo->gpu_mapping)
      munmap(kbase_bo->gpu_mapping, bo->size);

   if (!kbase_bo->same_va) {
      struct kbase_ioctl_mem_free req = { .gpu_addr = kbase_bo->gpu_va };
      if (ioctl(bo->dev->fd, KBASE_IOCTL_MEM_FREE, &req))
         mesa_loge("kbase: KBASE_IOCTL_MEM_FREE failed: %s", strerror(errno));
   }

   if (kbase_bo->dmabuf_fd >= 0)
      close(kbase_bo->dmabuf_fd);

   pan_kmod_dev_free(bo->dev, kbase_bo);
}

static struct pan_kmod_bo *
kbase_kmod_bo_import(UNUSED struct pan_kmod_dev *dev,
                     UNUSED uint32_t handle,
                     UNUSED uint64_t size)
{
   errno = ENOSYS;
   return NULL;
}

static struct pan_kmod_bo *
kbase_kmod_bo_import_fd(struct pan_kmod_dev *dev, int fd, uint64_t size)
{
   return kbase_kmod_import_dmabuf(dev, NULL, fd, size, 0, true);
}

static int
kbase_kmod_bo_export_fd(struct pan_kmod_bo *bo)
{
   struct kbase_kmod_bo *kbase_bo =
      container_of(bo, struct kbase_kmod_bo, base);

   if (kbase_bo->dmabuf_fd < 0) {
      errno = ENOSYS;
      return -1;
   }

   return fcntl(kbase_bo->dmabuf_fd, F_DUPFD_CLOEXEC, 3);
}

static off_t
kbase_kmod_bo_get_mmap_offset(struct pan_kmod_bo *bo)
{
   struct kbase_kmod_bo *kbase_bo =
      container_of(bo, struct kbase_kmod_bo, base);
   return (off_t)kbase_bo->gpu_va;
}

static void *
kbase_kmod_bo_mmap(struct pan_kmod_bo *bo, UNUSED int prot, UNUSED int flags,
                   void *host_addr)
{
   struct kbase_kmod_bo *kbase_bo =
      container_of(bo, struct kbase_kmod_bo, base);

   if (!kbase_bo->cpu_ptr) {
      errno = EINVAL;
      return MAP_FAILED;
   }

   if (host_addr == NULL || host_addr == kbase_bo->cpu_ptr)
      return kbase_bo->cpu_ptr;

   if (kbase_bo->dmabuf_fd < 0) {
      errno = ENOTSUP;
      return MAP_FAILED;
   }

   return mmap(host_addr, bo->size, PROT_READ | PROT_WRITE,
               MAP_SHARED | MAP_FIXED, kbase_bo->dmabuf_fd, 0);
}

static int
kbase_kmod_bo_munmap(struct pan_kmod_bo *bo, void *host_addr, size_t size)
{
   struct kbase_kmod_bo *kbase_bo =
      container_of(bo, struct kbase_kmod_bo, base);

   if (host_addr && host_addr != kbase_bo->cpu_ptr &&
       host_addr != kbase_bo->gpu_mapping)
      return munmap(host_addr, size);
   return 0;
}

static bool
kbase_kmod_bo_wait(UNUSED struct pan_kmod_bo *bo,
                   UNUSED int64_t timeout_ns,
                   UNUSED bool for_read_only_access)
{
   return true;
}

static int
kbase_kmod_cs_event_signal(struct pan_kmod_dev *dev)
{
   return ioctl(dev->fd, KBASE_IOCTL_CS_EVENT_SIGNAL) ? -1 : 0;
}

static int
kbase_kmod_flush_bo_map_syncs(struct pan_kmod_dev *dev)
{
   util_dynarray_foreach(&dev->pending_bo_syncs.array,
                         struct pan_kmod_deferred_bo_sync, sync) {
      struct kbase_kmod_bo *kbase_bo =
         container_of(sync->bo, struct kbase_kmod_bo, base);

      if (kbase_bo->cpu_gpu_coherent)
         continue;

      const bool flush = sync->type == PAN_KMOD_BO_SYNC_CPU_CACHE_FLUSH;
      struct kbase_ioctl_mem_sync req = {
         .handle = kbase_bo->gpu_va,
         .user_addr = (uintptr_t)kbase_bo->cpu_ptr + sync->start,
         .size = sync->size,
         .type = flush ? BASE_SYNCSET_OP_MSYNC : BASE_SYNCSET_OP_CSYNC,
      };

      if (pan_kmod_ioctl(dev->fd, KBASE_IOCTL_MEM_SYNC, &req)) {
         mesa_loge("kbase: KBASE_IOCTL_MEM_SYNC failed: %s", strerror(errno));
         return -1;
      }
   }

   return 0;
}

static void
kbase_kmod_bo_make_evictable(UNUSED struct pan_kmod_bo *bo)
{
}

static bool
kbase_kmod_bo_make_unevictable(UNUSED struct pan_kmod_bo *bo)
{
   return true;
}

/* -------------------------------------------------------------------------
 * VM management
 * ---------------------------------------------------------------------- */

static struct pan_kmod_vm *
kbase_kmod_vm_create(struct pan_kmod_dev *dev, uint32_t flags,
                     UNUSED uint64_t va_start, UNUSED uint64_t va_range)
{
   struct kbase_kmod_vm *kbase_vm = pan_kmod_dev_alloc(dev, sizeof(*kbase_vm));
   if (!kbase_vm)
      return NULL;

   pan_kmod_vm_init(&kbase_vm->base, dev, 0, flags);
   return &kbase_vm->base;
}

static void
kbase_kmod_vm_destroy(struct pan_kmod_vm *vm)
{
   struct kbase_kmod_vm *kbase_vm =
      container_of(vm, struct kbase_kmod_vm, base);

   pan_kmod_dev_free(vm->dev, kbase_vm);
}

static int
kbase_kmod_vm_bind(UNUSED struct pan_kmod_vm *vm,
                   enum pan_kmod_vm_op_mode mode,
                   struct pan_kmod_vm_op *ops, uint32_t op_count)
{
   if (mode == PAN_KMOD_VM_OP_MODE_ASYNC)
      return -1;

   for (uint32_t i = 0; i < op_count; i++) {
      struct pan_kmod_vm_op *op = &ops[i];

      if (op->type == PAN_KMOD_VM_OP_TYPE_MAP) {
         struct kbase_kmod_bo *kbase_bo =
            container_of(op->map.bo, struct kbase_kmod_bo, base);
         uint64_t va = kbase_bo->gpu_va + op->map.bo_offset;

         if (op->va.start == PAN_KMOD_VM_MAP_AUTO_VA) {
            op->va.start = va;
         } else if (op->va.start != va) {
            mesa_loge("kbase: cannot map BO at explicit VA 0x%" PRIx64
                      " (kbase-assigned VA is 0x%" PRIx64 ")",
                      op->va.start, va);
            return -1;
         }
      }
   }

   return 0;
}

static enum pan_kmod_vm_state
kbase_kmod_vm_query_state(UNUSED struct pan_kmod_vm *vm)
{
   return PAN_KMOD_VM_USABLE;
}

/* -------------------------------------------------------------------------
 * Timestamp & labelling
 * ---------------------------------------------------------------------- */

static uint64_t
kbase_kmod_query_timestamp(const struct pan_kmod_dev *dev)
{
   union kbase_ioctl_get_cpu_gpu_timeinfo req = {
      .in.request_flags = BASE_TIMEINFO_TIMESTAMP_FLAG,
   };

   if (ioctl(dev->fd, KBASE_IOCTL_GET_CPU_GPU_TIMEINFO, &req) == 0)
      return req.out.timestamp;

   return 0;
}

static void
kbase_kmod_bo_set_label(UNUSED struct pan_kmod_dev *dev,
                        UNUSED struct pan_kmod_bo *bo,
                        UNUSED const char *label)
{
}

/* -------------------------------------------------------------------------
 * JM atom management & submission
 * ---------------------------------------------------------------------- */

static struct kbase_atom_slot *
kbase_atom_alloc_try(struct kbase_kmod_dev *kd, struct pan_kmod_bo **bos,
                      uint32_t nbo, uint32_t core_req, bool no_waiter)
{
   simple_mtx_lock(&kd->atoms_lock);
   for (unsigned attempt = 0; attempt < 255; attempt++) {
      uint64_t num = (kd->next_atom_number++ % 255) + 1;
      bool used = false;

      for (unsigned i = 0; i < KBASE_MAX_ATOMS; i++) {
         if (kd->atoms[i].atom_number == num) {
            used = true;
            break;
         }
      }
      if (used)
         continue;

      for (unsigned i = 0; i < KBASE_MAX_ATOMS; i++) {
         if (!kd->atoms[i].atom_number) {
            struct kbase_atom_slot *s = &kd->atoms[i];
            s->atom_number = num;
            s->completed = s->errored = false;
            s->waiters = no_waiter ? 0 : 1;
            s->core_req = core_req;
            kd->atom_failed[num] = false;
            kd->last_event_code[num] = 0;
            kd->last_done_atom_ctx[num] = 0;
            kd->last_done_code_ctx[num] = 0;
            s->nbo = MIN2(nbo, ARRAY_SIZE(s->bos));
            for (uint32_t j = 0; j < s->nbo; j++)
               s->bos[j] = bos[j];
            simple_mtx_unlock(&kd->atoms_lock);
            return s;
         }
      }
   }
   simple_mtx_unlock(&kd->atoms_lock);
   return NULL;
}

static void
kbase_atom_process_event_locked(struct kbase_kmod_dev *kd,
                                 const struct base_jd_event_v2 *ev)
{
   unsigned num = ev->atom_number;
   bool errored = ev->event_code != BASE_JD_EVENT_DONE;
   kd->last_event_code[num] = ev->event_code;
   kd->atom_failed[num] = errored;
   kd->last_done_atom_ctx[num] = num;
   kd->last_done_code_ctx[num] = ev->event_code;

   for (unsigned i = 0; i < KBASE_MAX_ATOMS; i++) {
      if (num && kd->atoms[i].atom_number == num) {
         struct kbase_atom_slot *s = &kd->atoms[i];
         s->completed = true;
         s->errored = errored;
         if (errored)
            mesa_loge("kbase: G52 JM atom %u failed: event=0x%x core_req=0x%x",
                      num, ev->event_code, s->core_req);
         if (s->waiters == 0)
            s->atom_number = 0;
         return;
      }
   }
}

static int
kbase_drain_events(struct kbase_kmod_dev *kd, int timeout_ms)
{
   struct pollfd pfd = { .fd = kd->base.fd, .events = POLLIN };
   int ret = poll(&pfd, 1, timeout_ms);
   if (ret <= 0)
      return ret < 0 && errno != EINTR ? -1 : 0;
   if (!(pfd.revents & POLLIN))
      return -1;

   static int ev_batch = -1;
   if (ev_batch < 0) {
      const char *e = getenv("PANVK_KBASE_EVENT_BATCH");
      ev_batch = !(e && e[0] == '0');
   }
   const unsigned max_ev = ev_batch ? 16 : 1;

   simple_mtx_lock(&kd->atoms_read_lock);
   for (unsigned i = 0; i < KBASE_MAX_ATOMS; i++) {
      struct pollfd rfd = { .fd = kd->base.fd, .events = POLLIN };
      ret = poll(&rfd, 1, 0);
      if (ret <= 0) {
         ret = ret < 0 && errno != EINTR ? -1 : 0;
         break;
      }
      if (!(rfd.revents & POLLIN)) {
         ret = -1;
         break;
      }

      struct base_jd_event_v2 ev[16];
      ssize_t n;
      do {
         n = read(kd->base.fd, ev, max_ev * sizeof(ev[0]));
      } while (n < 0 && errno == EINTR);
      if (n <= 0 || n % (ssize_t)sizeof(ev[0])) {
         ret = -1;
         break;
      }

      const unsigned got = n / sizeof(ev[0]);
      simple_mtx_lock(&kd->atoms_lock);
      for (unsigned j = 0; j < got; j++)
         kbase_atom_process_event_locked(kd, &ev[j]);
      simple_mtx_unlock(&kd->atoms_lock);
      ret = 0;
      if (got < max_ev)
         break;
   }
   simple_mtx_unlock(&kd->atoms_read_lock);
   return ret;
}

static unsigned
kbase_reclaim_completed(struct kbase_kmod_dev *kd)
{
   unsigned n = 0;
   simple_mtx_lock(&kd->atoms_lock);
   for (unsigned i = 0; i < KBASE_MAX_ATOMS; i++) {
      if (kd->atoms[i].atom_number && kd->atoms[i].completed) {
         kd->atoms[i].atom_number = 0;
         n++;
      }
   }
   simple_mtx_unlock(&kd->atoms_lock);
   return n;
}

static struct kbase_atom_slot *
kbase_atom_alloc(struct kbase_kmod_dev *kd, struct pan_kmod_bo **bos,
                 uint32_t nbo, uint32_t core_req, bool no_waiter)
{
   for (unsigned tries = 0; tries < 10000; tries++) {
      struct kbase_atom_slot *s =
         kbase_atom_alloc_try(kd, bos, nbo, core_req, no_waiter);
      if (s)
         return s;
      if (kbase_drain_events(kd, 0) < 0)
         return NULL;
      if (!kbase_reclaim_completed(kd) && kbase_drain_events(kd, 1) < 0)
         return NULL;
   }

   mesa_loge("kbase: JM atom table is full");
   return NULL;
}

static bool
kbase_wait_atom(struct kbase_kmod_dev *kd, uint64_t atom_num,
                 int64_t timeout_ns)
{
   if (!atom_num)
      return true;
   if (atom_num >= KBASE_MAX_ATOMS) {
      errno = EINVAL;
      return false;
   }

   int64_t deadline = timeout_ns < 0 ? -1 :
                      os_time_get_absolute_timeout(timeout_ns);
   if (kbase_drain_events(kd, 0) < 0)
      return false;

   const int64_t wait_t0 = os_time_get_nano();
   int64_t next_stall_log = wait_t0 + 2000000000ll;

   for (;;) {
      simple_mtx_lock(&kd->atoms_lock);
      bool present = false;
      for (unsigned i = 0; i < KBASE_MAX_ATOMS; i++) {
         struct kbase_atom_slot *s = &kd->atoms[i];
         if (s->atom_number != atom_num)
            continue;
         present = true;
         if (s->completed) {
            bool ok = !s->errored;
            if (s->waiters > 0 && --s->waiters == 0)
               s->atom_number = 0;
            simple_mtx_unlock(&kd->atoms_lock);
            return ok;
         }
         break;
      }

      if (!present) {
         if (kd->atom_failed[atom_num]) {
            simple_mtx_unlock(&kd->atoms_lock);
            return false;
         }
         if (kd->last_done_atom_ctx[atom_num] == atom_num) {
            bool ok = kd->last_done_code_ctx[atom_num] == BASE_JD_EVENT_DONE;
            simple_mtx_unlock(&kd->atoms_lock);
            return ok;
         }
      }
      simple_mtx_unlock(&kd->atoms_lock);

      const int64_t now_ns = os_time_get_nano();
      if (now_ns >= next_stall_log) {
         mesa_loge("kbase: STALL waiting atom %" PRIu64 " for %" PRId64 " ms",
                   atom_num, (now_ns - wait_t0) / 1000000);
         next_stall_log = now_ns + 2000000000ll;
      }

      if (deadline >= 0 && now_ns >= deadline)
         return false;
      if (kbase_drain_events(kd, 1) < 0)
         return false;
   }
}

uint64_t
kbase_kmod_job_submit(struct pan_kmod_dev *dev, uint64_t jc,
                      uint32_t core_req, struct pan_kmod_bo **bos,
                      uint32_t nbo, struct base_external_resource *ext_res,
                      uint32_t next_res)
{
   struct kbase_kmod_dev *kd = container_of(dev, struct kbase_kmod_dev, base);
   if (kd->is_csf) {
      errno = ENOTSUP;
      return 0;
   }
   if (ext_res && next_res > UINT16_MAX) {
      errno = EINVAL;
      return 0;
   }

   struct kbase_atom_slot *slot = kbase_atom_alloc(kd, bos, nbo, core_req, false);
   if (!slot)
      return 0;

   struct base_jd_atom atom = {
      .jc = jc,
      .core_req = core_req,
      .atom_number = (uint8_t)slot->atom_number,
   };
   if (ext_res && next_res) {
      atom.extres_list = (uintptr_t)ext_res;
      atom.nr_extres = (uint16_t)next_res;
      atom.core_req |= BASE_JD_REQ_EXTERNAL_RESOURCES;
   }

   struct {
      __u64 seq_nr;
      struct base_jd_atom atom;
   } w = { .atom = atom };
   struct kbase_ioctl_job_submit sub = {
      .addr = kd->atom_seq_nr ? (uintptr_t)&w : (uintptr_t)&atom,
      .nr_atoms = 1,
      .stride = kd->atom_stride,
   };
   if (ioctl(dev->fd, KBASE_IOCTL_JOB_SUBMIT, &sub) < 0) {
      mesa_loge("kbase: JOB_SUBMIT failed: %s", strerror(errno));
      simple_mtx_lock(&kd->atoms_lock);
      slot->atom_number = 0;
      simple_mtx_unlock(&kd->atoms_lock);
      return 0;
   }
   return atom.atom_number;
}

uint64_t
kbase_kmod_job_submit_dep(struct pan_kmod_dev *dev, uint64_t jc,
                          uint32_t core_req, struct pan_kmod_bo **bos,
                          uint32_t nbo, uint64_t dep0, uint8_t dep0_type,
                          uint64_t dep1, uint8_t dep1_type, bool no_waiter)
{
   struct kbase_kmod_dev *kd = container_of(dev, struct kbase_kmod_dev, base);
   if (kd->is_csf) {
      errno = ENOTSUP;
      return 0;
   }

   struct kbase_atom_slot *slot =
      kbase_atom_alloc(kd, bos, nbo, core_req, no_waiter);
   if (!slot)
      return 0;

   struct base_jd_atom atom = {
      .jc = jc,
      .core_req = core_req,
      .atom_number = (uint8_t)slot->atom_number,
   };
   uint64_t deps[2] = { dep0, dep1 };
   uint8_t types[2] = { dep0_type, dep1_type };
   if (deps[1] == deps[0])
      deps[1] = 0;
   for (unsigned i = 0; i < 2; i++) {
      bool use = deps[i] && types[i] && deps[i] != atom.atom_number;
      atom.pre_dep[i].atom_id = use ? (uint8_t)deps[i] : 0;
      atom.pre_dep[i].dependency_type = use ? types[i] : 0;
   }

   struct {
      __u64 seq_nr;
      struct base_jd_atom atom;
   } w = { .atom = atom };
   struct kbase_ioctl_job_submit sub = {
      .addr = kd->atom_seq_nr ? (uintptr_t)&w : (uintptr_t)&atom,
      .nr_atoms = 1,
      .stride = kd->atom_stride,
   };
   if (ioctl(dev->fd, KBASE_IOCTL_JOB_SUBMIT, &sub) < 0) {
      mesa_loge("kbase: JOB_SUBMIT(dep) failed: %s", strerror(errno));
      simple_mtx_lock(&kd->atoms_lock);
      slot->atom_number = 0;
      simple_mtx_unlock(&kd->atoms_lock);
      return 0;
   }
   return atom.atom_number;
}

void
kbase_kmod_atom_release(struct pan_kmod_dev *dev, uint64_t atom_num)
{
   struct kbase_kmod_dev *kd = container_of(dev, struct kbase_kmod_dev, base);
   if (kd->is_csf || !atom_num)
      return;

   simple_mtx_lock(&kd->atoms_lock);
   for (unsigned i = 0; i < KBASE_MAX_ATOMS; i++) {
      struct kbase_atom_slot *s = &kd->atoms[i];
      if (s->atom_number != atom_num)
         continue;
      if (s->waiters > 0)
         s->waiters--;
      if (s->waiters == 0 && s->completed)
         s->atom_number = 0;
      break;
   }
   simple_mtx_unlock(&kd->atoms_lock);
}

bool
kbase_kmod_job_submit_retry(struct pan_kmod_dev *dev, uint64_t jc,
                            uint32_t core_req, struct pan_kmod_bo **bos,
                            uint32_t nbo, struct base_external_resource *ext_res,
                            uint32_t next_res, int max_attempts)
{
   struct kbase_kmod_dev *kd = container_of(dev, struct kbase_kmod_dev, base);
   if (kd->is_csf) {
      errno = ENOTSUP;
      return false;
   }

   for (int attempt = 0; attempt < max_attempts; attempt++) {
      uint64_t atom = kbase_kmod_job_submit(dev, jc, core_req, bos, nbo,
                                           ext_res, next_res);
      if (!atom)
         return false;
      if (kbase_kmod_wait_atom(dev, atom, -1))
         return true;

      if (attempt + 1 < max_attempts) {
         int64_t delay_ms = 400ll * (attempt + 1);
         struct timespec ts = {
            .tv_sec = delay_ms / 1000,
            .tv_nsec = (delay_ms % 1000) * 1000000,
         };
         while (nanosleep(&ts, &ts) && errno == EINTR)
            ;
      }
   }
   return false;
}

void
kbase_kmod_jm_clean_imports(struct pan_kmod_dev *dev)
{
   struct kbase_kmod_dev *kd = container_of(dev, struct kbase_kmod_dev, base);

   simple_mtx_lock(&kd->nc_lock);
   list_for_each_entry(struct kbase_kmod_bo, bo, &kd->nc_bos, nc_link) {
      struct dma_buf_sync sync = {
         .flags = DMA_BUF_SYNC_END | DMA_BUF_SYNC_WRITE,
      };
      int ret;
      do {
         ret = ioctl(bo->dmabuf_fd, DMA_BUF_IOCTL_SYNC, &sync);
      } while (ret && (errno == EINTR || errno == EAGAIN));
      if (ret)
         mesa_logw_once("kbase: DMA_BUF_IOCTL_SYNC failed: %s",
                        strerror(errno));
   }
   simple_mtx_unlock(&kd->nc_lock);
}

bool
kbase_kmod_wait_atom(struct pan_kmod_dev *dev, uint64_t atom_number,
                     int64_t timeout_ns)
{
   struct kbase_kmod_dev *kd = container_of(dev, struct kbase_kmod_dev, base);
   if (kd->is_csf) {
      errno = ENOTSUP;
      return false;
   }
   return kbase_wait_atom(kd, atom_number, timeout_ns);
}

const struct pan_kmod_ops kbase_kmod_ops = {
   .dev_create              = kbase_kmod_dev_create,
   .dev_destroy             = kbase_kmod_dev_destroy,
   .dev_query_user_va_range = kbase_kmod_dev_query_user_va_range,
   .bo_alloc                = kbase_kmod_bo_alloc,
   .bo_free                 = kbase_kmod_bo_free,
   .bo_import               = kbase_kmod_bo_import,
   .bo_import_fd            = kbase_kmod_bo_import_fd,
   .bo_export_fd            = kbase_kmod_bo_export_fd,
   .bo_get_mmap_offset      = kbase_kmod_bo_get_mmap_offset,
   .bo_mmap                 = kbase_kmod_bo_mmap,
   .bo_munmap               = kbase_kmod_bo_munmap,
   .flush_bo_map_syncs      = kbase_kmod_flush_bo_map_syncs,
   .cs_event_signal         = kbase_kmod_cs_event_signal,
   .bo_wait                 = kbase_kmod_bo_wait,
   .bo_make_evictable       = kbase_kmod_bo_make_evictable,
   .bo_make_unevictable     = kbase_kmod_bo_make_unevictable,
   .vm_create               = kbase_kmod_vm_create,
   .vm_destroy              = kbase_kmod_vm_destroy,
   .vm_bind                 = kbase_kmod_vm_bind,
   .vm_query_state          = kbase_kmod_vm_query_state,
   .query_timestamp         = kbase_kmod_query_timestamp,
   .bo_set_label            = kbase_kmod_bo_set_label,
};
