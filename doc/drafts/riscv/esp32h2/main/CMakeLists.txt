# The ris object is built by build.sh before idf.py runs; it is linked
# into the main component like a prebuilt library.
idf_component_register(SRCS "main.c" INCLUDE_DIRS "."
                       REQUIRES esp_driver_gpio)
add_prebuilt_library(ris_probe "${CMAKE_CURRENT_LIST_DIR}/../build-ris/libris_probe.a")
target_link_libraries(${COMPONENT_LIB} PRIVATE ris_probe)
