/*
 * The smallest app: an ark_app_update that does nothing.
 *
 * It only checks that the assembly kernel calls the app and gets control
 * back: the kernel logs "ark os: the app's update returned" after the call.
 * Build and run it with:
 *   ./build_os.sh asm test run
 *
 * The kernel passes three pointers (ArkAppMemory, ArkInput, ArkOutput from
 * include/ark/platform.h). This app doesn't use them, so it doesn't need
 * that header yet.
 */

void ark_app_update(void *memory, const void *input, void *output) {
    (void)memory;
    (void)input;
    (void)output;
}
