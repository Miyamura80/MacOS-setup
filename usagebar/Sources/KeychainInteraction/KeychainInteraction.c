#include "KeychainInteraction.h"
// Inspect the legacy login Keychain's lock state without retrieving secrets,
// changing access controls, or requesting any authentication UI.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
OSStatus UsageBarKeychainIsUnlocked(bool *unlocked) {
    *unlocked = false;
    SecKeychainRef keychain = NULL;
    OSStatus status = SecKeychainCopyDefault(&keychain);
    if (status != errSecSuccess) return status;
    SecKeychainStatus keychainStatus = 0;
    status = SecKeychainGetStatus(keychain, &keychainStatus);
    CFRelease(keychain);
    if (status == errSecSuccess) *unlocked = (keychainStatus & kSecUnlockStateStatus) != 0;
    return status;
}
#pragma clang diagnostic pop
