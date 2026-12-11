#include <assert.h>
#define main m1520d_cups_filter_entry
#include "../src/cups-filter.c"
#undef main

static void check(const char *args, bool expected)
{
    cups_option_t *options = NULL;
    int count = cupsParseOptions(args, 0, &options);
    bool valid = !duplex_requested(count, options) || duplex_options_supported(count, options);
    if (expected != valid)
        fprintf(stderr, "Unexpected duplex validation for %s\n", args);
    assert(valid == expected);
    cupsFreeOptions(count, options);
}

int main(void)
{
    check("sides=one-sided media=A5,Main,Labels", true);
    check("Duplex=None media-col={media-type=stationery-heavyweight}", true);
    check("sides=two-sided-long-edge media=A4,Main,Stationery", true);
    check("sides=two-sided-short-edge media=Letter,Tray1", true);
    check("Duplex=DuplexTumble media=iso_a4_210x297mm,stationery-recycled", true);
    check("Duplex=DuplexNoTumble media-col={media-source=main media-size={x-dimension=21590 y-dimension=27940} media-type=stationery}", true);
    check("sides=two-sided-long-edge media-col={media-size={x-dimension=21000 y-dimension=29700} media-type=stationery-recycled}", true);
    check("sides=two-sided-long-edge media=A5", false);
    check("Duplex=DuplexNoTumble PageSize=A4 PageRegion=A5", false);
    check("sides=two-sided-short-edge media=A4,Tray1,Labels", false);
    check("Duplex=DuplexTumble media=A4,stationery-heavyweight", false);
    check("sides=two-sided-long-edge media-col={media-size={x-dimension=14800 y-dimension=21000}}", false);
    check("sides=two-sided-long-edge media-col={media-size={x-dimension=21000 y-dimension=29700} media-type=labels}", false);
    check("Duplex=DuplexNoTumble media-col={media-type=stationery-heavyweight} MediaType=Stationery", false);
    check("sides=two-sided-short-edge media-col={media-size-name=iso_a5_148x210mm}", false);
    check("Duplex=DuplexTumble media-col={media-size={x-dimension=21000}}", false);
    check("Duplex=DuplexTumble media-col={media-size={x-dimension=21000a y-dimension=29700}}", false);
    check("Duplex=DuplexTumble media-col={media-size={x-dimension=21000 y-dimension=29700}", false);
    check("Duplex=DuplexTumble media-col=invalid", false);
    check("Duplex=DuplexTumble media=Main,A4", true);
    check("Duplex=DuplexTumble media=stationery-recycled,Letter,Tray1", true);
    check("Duplex=DuplexTumble media=A4,Letter", false);
    check("Duplex=DuplexTumble media=Main,", false);
    cups_page_header2_t header = {0};
    assert(duplex_raster_supported(&header, 20990, 29704));
    strcpy(header.cupsPageSizeName, "A4");
    header.PageSize[0] = 595;
    header.PageSize[1] = 841;
    assert(duplex_raster_supported(&header, 20990, 29669));
    assert(!duplex_raster_supported(&header, 21590, 27940));
    header.cupsPageSize[1] = 841.0f;
    assert(!duplex_raster_supported(&header, 20990, 29669));
    assert(!duplex_raster_supported(&header, 14800, 21000));
    strcpy(header.MediaType, "Labels");
    assert(!duplex_raster_supported(&header, 21000, 29700));
    puts("CUPS duplex options, nested collections, media lists and raster guards: OK");
    return 0;
}
