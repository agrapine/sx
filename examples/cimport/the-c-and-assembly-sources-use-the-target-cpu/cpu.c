int c_crc(void) {
#if defined(__ARM_FEATURE_CRC32) || defined(__SSE4_2__)
    return 1;
#else
    return 0;
#endif
}
