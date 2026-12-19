// Calls the snapshot system calls directly, so the experiment sees errno.
// Usage: snap caps|list VOLUME | snap create|delete VOLUME NAME
//        | snap mount VOLUME NAME DIRECTORY | snap clone FILE COPY
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/clonefile.h>
#include <sys/snapshot.h>
#include <unistd.h>

static int report(const char *call, int result) {
    if (result < 0) {
        printf("%s: errno %d (%s)\n", call, errno, strerror(errno));
        return 1;
    }
    printf("%s: ok\n", call);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 3) return 64;
    const char *verb = argv[1];
    if (!strcmp(verb, "clone") && argc == 4)
        return report("clonefile", clonefile(argv[2], argv[3], 0));
    if (!strcmp(verb, "caps")) {
        struct attrlist want = {.bitmapcount = ATTR_BIT_MAP_COUNT,
                                .volattr = ATTR_VOL_INFO | ATTR_VOL_CAPABILITIES};
        struct { uint32_t size; vol_capabilities_attr_t caps; } __attribute__((packed, aligned(4))) got;
        if (getattrlist(argv[2], &want, &got, sizeof got, 0) < 0) return report("getattrlist", -1);
        uint32_t bits = got.caps.capabilities[VOL_CAPABILITIES_INTERFACES] &
                        got.caps.valid[VOL_CAPABILITIES_INTERFACES];
        printf("snapshots: %s, clones: %s\n", bits & VOL_CAP_INT_SNAPSHOT ? "yes" : "no",
               bits & VOL_CAP_INT_CLONE ? "yes" : "no");
        return 0;
    }
    int volume = open(argv[2], O_RDONLY | O_DIRECTORY);
    if (volume < 0) return report("open", -1);
    if (!strcmp(verb, "list")) {
        struct attrlist want = {.bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = ATTR_BULK_REQUIRED};
        char buffer[8192];
        int count = fs_snapshot_list(volume, &want, buffer, sizeof buffer, 0);
        if (count < 0) return report("fs_snapshot_list", -1);
        printf("fs_snapshot_list: ok, %d snapshot(s)\n", count);
        return 0;
    }
    if (!strcmp(verb, "create") && argc == 4)
        return report("fs_snapshot_create", fs_snapshot_create(volume, argv[3], 0));
    if (!strcmp(verb, "delete") && argc == 4)
        return report("fs_snapshot_delete", fs_snapshot_delete(volume, argv[3], 0));
    if (!strcmp(verb, "mount") && argc == 5)
        return report("fs_snapshot_mount", fs_snapshot_mount(volume, argv[4], argv[3], 0));
    return 64;
}
