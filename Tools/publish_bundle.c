// Preserve the installed app directory (and login bookmarks to it). Exchange
// its entire signed Contents tree with the verified one in a single syscall.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int open_installed_bundle(const char *path) {
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat status;
    if (fstat(fd, &status) == 0 && status.st_uid == getuid() && !(status.st_mode & 022) &&
        fstatat(fd, "Contents", &status, AT_SYMLINK_NOFOLLOW) == 0 && S_ISDIR(status.st_mode)) return fd;
    close(fd);
    return -1;
}

int main(int argc, char **argv) {
    if (argc != 3) return 64;
    const char *staged = argv[1], *destination = argv[2];
    if (renamex_np(staged, destination, RENAME_EXCL) == 0) return 0;
    if (errno != EEXIST) {
        perror("Installing the verified app");
        return 1;
    }

    int destination_fd = open_installed_bundle(destination);
    if (destination_fd < 0) {
        fputs("Existing app must be owner-controlled with a regular Contents directory.\n", stderr);
        return 1;
    }
    DIR *directory = fdopendir(destination_fd);
    if (!directory) { perror("Checking app directory"); return 1; }
    struct dirent *entry;
    errno = 0;
    while ((entry = readdir(directory)) != NULL) {
        if (strcmp(entry->d_name, ".") && strcmp(entry->d_name, "..") && strcmp(entry->d_name, "Contents")) {
            fputs("Unexpected item alongside the installed app's Contents directory.\n", stderr);
            return 1;
        }
    }
    if (errno) { perror("Reading app directory"); return 1; }
    int staged_fd = open(staged, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (staged_fd < 0 || renameatx_np(staged_fd, "Contents", destination_fd, "Contents", RENAME_SWAP) != 0) {
        perror("Replacing the verified app contents");
        return 1;
    }
    close(staged_fd);
    closedir(directory);
    return 0;
}
