#include <pappl/pappl.h>
#include <stdlib.h>
#include <string.h>

static void set_fixture_queue_limit(pappl_printer_t *printer, int production_limit)
{
    const char *limit = getenv("M1520D_TEST_QUEUE_LIMIT");
    papplPrinterSetMaxActiveJobs(printer, limit && strcmp(limit, "12") == 0 ? 12 : production_limit);
}

#define papplPrinterSetMaxActiveJobs set_fixture_queue_limit
#define main run_fixture_server
#include "../src/main.c"
#undef main
#undef papplPrinterSetMaxActiveJobs

int main(int argc, char **argv)
{
    if (argc != 4 || strcmp(argv[1], "serve") != 0 ||
        !getenv("M1520D_TEST_STATE") || !getenv("M1520D_TEST_OUTPUT"))
        return EXIT_FAILURE;
    return run_fixture_server(argc, argv);
}
