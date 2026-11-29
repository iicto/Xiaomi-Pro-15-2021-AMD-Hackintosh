/*
 * macOS DirectHW 轻量级 OS 访问后端，供 libryzenadj (api.c / nb_smu_ops.c) 静态链接。
 * 通过 DirectHWService IOUserClient 使用 PCI Type-1 (0xCF8/0xCFC) 访问 AMD Host Bridge
 * (0:0:0) SMN 寄存器 (0xB8/0xBC)，并支持 kPrepareMap 映射 SMU PM Table 物理内存。
 */

#include <AvailabilityMacros.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "nb_smu_ops.h"

#ifndef kIOMainPortDefault
#define kIOMainPortDefault kIOMasterPortDefault
#endif

enum {
    kDirectHWReadIO     = 0,
    kDirectHWWriteIO    = 1,
    kDirectHWPrepareMap = 2,
};

typedef struct {
    uint64_t offset;
    uint64_t width;
    uint64_t data;
} directhw_iomem_t;

typedef struct {
    uint64_t addr;
    uint64_t size;
} directhw_map_t;

static pthread_mutex_t g_dhw_lock = PTHREAD_MUTEX_INITIALIZER;
static io_connect_t    g_dhw_conn = IO_OBJECT_NULL;
static mach_vm_address_t g_pm_virt = 0;
static mach_vm_size_t    g_pm_size = 0;

static bool dhw_write32(uint16_t port, uint32_t value) {
    if (g_dhw_conn == IO_OBJECT_NULL) {
        return false;
    }
    directhw_iomem_t in = { .offset = port, .width = 4, .data = value };
    directhw_iomem_t out = { 0 };
    size_t out_len = sizeof(out);
    kern_return_t kr = IOConnectCallStructMethod(g_dhw_conn, kDirectHWWriteIO,
                                                 &in, sizeof(in), &out, &out_len);
    return kr == KERN_SUCCESS;
}

static bool dhw_read32(uint16_t port, uint32_t *value) {
    if (g_dhw_conn == IO_OBJECT_NULL || !value) {
        return false;
    }
    directhw_iomem_t in = { .offset = port, .width = 4, .data = 0 };
    directhw_iomem_t out = { 0 };
    size_t out_len = sizeof(out);
    kern_return_t kr = IOConnectCallStructMethod(g_dhw_conn, kDirectHWReadIO,
                                                 &in, sizeof(in), &out, &out_len);
    if (kr != KERN_SUCCESS) {
        return false;
    }
    *value = (uint32_t)(out.data & 0xFFFFFFFFU);
    return true;
}

os_access_obj_t *init_os_access_obj(void) {
    if (geteuid() != 0) {
        return NULL;
    }

    pthread_mutex_lock(&g_dhw_lock);
    if (g_dhw_conn != IO_OBJECT_NULL) {
        if (g_pm_virt != 0) {
            IOConnectUnmapMemory(g_dhw_conn, 0, mach_task_self(), g_pm_virt);
            g_pm_virt = 0;
            g_pm_size = 0;
        }
        IOServiceClose(g_dhw_conn);
        g_dhw_conn = IO_OBJECT_NULL;
    }

    io_service_t svc = IOServiceGetMatchingService(MACH_PORT_NULL,
                                                   IOServiceMatching("DirectHWService"));
    if (svc == IO_OBJECT_NULL) {
        pthread_mutex_unlock(&g_dhw_lock);
        return NULL;
    }

    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, &g_dhw_conn);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS || g_dhw_conn == IO_OBJECT_NULL) {
        g_dhw_conn = IO_OBJECT_NULL;
        pthread_mutex_unlock(&g_dhw_lock);
        return NULL;
    }

    // 预检 Bus 0 Dev 0 Func 0 Vendor ID，避免总线上不存在 AMD Host Bridge 时死循环
    uint32_t vid_did = 0xFFFFFFFFU;
    if (!dhw_write32(0xCF8, 0x80000000U) || !dhw_read32(0xCFC, &vid_did) ||
        (vid_did & 0xFFFFU) != 0x1022U) {
        IOServiceClose(g_dhw_conn);
        g_dhw_conn = IO_OBJECT_NULL;
        pthread_mutex_unlock(&g_dhw_lock);
        return NULL;
    }
    pthread_mutex_unlock(&g_dhw_lock);

    os_access_obj_t *obj = (os_access_obj_t *)calloc(1, sizeof(os_access_obj_t));
    return obj;
}

int init_mem_obj(os_access_obj_t *os_access, const uintptr_t physAddr) {
    (void)os_access;
    if (physAddr == 0) {
        return -1;
    }

    pthread_mutex_lock(&g_dhw_lock);
    if (g_dhw_conn == IO_OBJECT_NULL) {
        pthread_mutex_unlock(&g_dhw_lock);
        return -1;
    }
    if (g_pm_virt != 0) {
        pthread_mutex_unlock(&g_dhw_lock);
        return 0;
    }

    directhw_map_t in = { .addr = (uint64_t)physAddr, .size = 0x1000 };
    directhw_map_t out = { 0 };
    size_t out_len = sizeof(out);
    kern_return_t kr = IOConnectCallStructMethod(g_dhw_conn, kDirectHWPrepareMap,
                                                 &in, sizeof(in), &out, &out_len);
    if (kr != KERN_SUCCESS) {
        pthread_mutex_unlock(&g_dhw_lock);
        return -1;
    }

    mach_vm_address_t virt = 0;
    mach_vm_size_t    size = 0;
    kr = IOConnectMapMemory(g_dhw_conn, 0, mach_task_self(), &virt, &size,
                            kIOMapAnywhere | kIOMapInhibitCache);
    usleep(1000);
    if (kr != KERN_SUCCESS || virt == 0) {
        pthread_mutex_unlock(&g_dhw_lock);
        return -1;
    }

    g_pm_virt = virt;
    g_pm_size = size;
    pthread_mutex_unlock(&g_dhw_lock);
    return 0;
}

int copy_pm_table(const os_access_obj_t *obj, void *buffer, const size_t size) {
    (void)obj;
    if (!buffer || size == 0) {
        return -1;
    }
    pthread_mutex_lock(&g_dhw_lock);
    if (g_pm_virt == 0 || size > (size_t)g_pm_size) {
        pthread_mutex_unlock(&g_dhw_lock);
        return -1;
    }
    memcpy(buffer, (const void *)(uintptr_t)g_pm_virt, size);
    pthread_mutex_unlock(&g_dhw_lock);
    return 0;
}

int compare_pm_table(const void *buffer, const size_t size) {
    if (!buffer || size == 0) {
        return -1;
    }
    pthread_mutex_lock(&g_dhw_lock);
    if (g_pm_virt == 0 || size > (size_t)g_pm_size) {
        pthread_mutex_unlock(&g_dhw_lock);
        return -1;
    }
    int cmp = memcmp(buffer, (const void *)(uintptr_t)g_pm_virt, size);
    pthread_mutex_unlock(&g_dhw_lock);
    return cmp;
}

void free_os_access_obj(os_access_obj_t *obj) {
    pthread_mutex_lock(&g_dhw_lock);
    if (g_dhw_conn != IO_OBJECT_NULL) {
        if (g_pm_virt != 0) {
            IOConnectUnmapMemory(g_dhw_conn, 0, mach_task_self(), g_pm_virt);
            g_pm_virt = 0;
            g_pm_size = 0;
        }
        IOServiceClose(g_dhw_conn);
        g_dhw_conn = IO_OBJECT_NULL;
    }
    pthread_mutex_unlock(&g_dhw_lock);
    free(obj);
}

uint32_t smn_reg_read(const os_access_obj_t *obj, const uint32_t addr) {
    (void)obj;
    uint32_t value = 0;
    pthread_mutex_lock(&g_dhw_lock);
    if (dhw_write32(0xCF8, 0x80000000U | NB_PCI_REG_ADDR_ADDR) &&
        dhw_write32(0xCFC, addr & ~0x3U) &&
        dhw_write32(0xCF8, 0x80000000U | NB_PCI_REG_DATA_ADDR)) {
        dhw_read32(0xCFC, &value);
    }
    pthread_mutex_unlock(&g_dhw_lock);
    return value;
}

void smn_reg_write(const os_access_obj_t *obj, const uint32_t addr, const uint32_t data) {
    (void)obj;
    pthread_mutex_lock(&g_dhw_lock);
    if (dhw_write32(0xCF8, 0x80000000U | NB_PCI_REG_ADDR_ADDR) &&
        dhw_write32(0xCFC, addr) &&
        dhw_write32(0xCF8, 0x80000000U | NB_PCI_REG_DATA_ADDR)) {
        dhw_write32(0xCFC, data);
    }
    pthread_mutex_unlock(&g_dhw_lock);
}

bool is_using_smu_driver(void) {
    return false;
}
