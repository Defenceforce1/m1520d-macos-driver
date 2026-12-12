#include <pappl/pappl.h>
#include <stdlib.h>
#include <launch.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#include <errno.h>

// Inherited loopback listeners only. Emulate launchd wildcard metadata
// for the production descriptor validator without opening a LAN socket.
static int fixture_socket(const char *name, int **fds, size_t *count)
{
    const char *pair = getenv("M1520D_TEST_LISTENERS");
    int first, second;
    if (!pair || strcmp(name, "Listener") || sscanf(pair, "%d,%d", &first, &second) != 2) return ENOENT;
    *fds = calloc(2, sizeof(int));
    if (!*fds) return ENOMEM;
    (*fds)[0] = first;
    (*fds)[1] = second;
    *count = 2;
    return 0;
}

static int fixture_name(int fd, struct sockaddr *addr, socklen_t *length)
{
    if (getsockname(fd, addr, length)) return -1;
    if (addr->sa_family == AF_INET) {
        struct sockaddr_in *v4 = (struct sockaddr_in *)addr;
        if (v4->sin_addr.s_addr != htonl(INADDR_LOOPBACK)) return -1;
        v4->sin_addr.s_addr = htonl(INADDR_ANY);
    } else if (addr->sa_family == AF_INET6) {
        struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)addr;
        if (!IN6_IS_ADDR_LOOPBACK(&v6->sin6_addr)) return -1;
        v6->sin6_addr = in6addr_any;
    } else return -1;
    return 0;
}

#define launch_activate_socket fixture_socket
#define getsockname fixture_name
#include <string.h>

static void set_fixture_queue_limit(pappl_printer_t *printer, int production_limit)
{
    const char *limit = getenv("M1520D_TEST_QUEUE_LIMIT");
    papplPrinterSetMaxActiveJobs(printer, limit && strcmp(limit, "12") == 0 ? 12 : production_limit);
}

// Emulate the external publisher on the loopback fixture without loading
// a real launchd service or opening a LAN listener.
#define papplSystemCreate(flags, ...) papplSystemCreate((flags) | PAPPL_SOPTIONS_EXTERNAL_DNSSD, __VA_ARGS__)
#define papplPrinterSetMaxActiveJobs set_fixture_queue_limit
#define main run_fixture_server
#include "../src/main.c"
#undef main
#undef papplSystemCreate
#undef papplPrinterSetMaxActiveJobs

int main(int argc, char **argv)
{
    if (argc != 4 || strcmp(argv[1], "serve") != 0 ||
        !getenv("M1520D_TEST_STATE") || !getenv("M1520D_TEST_OUTPUT"))
        return EXIT_FAILURE;
    if (getenv("M1520D_TEST_LISTENERS")) argv[1] = "activate-shared";
    return run_fixture_server(argc, argv);
}
