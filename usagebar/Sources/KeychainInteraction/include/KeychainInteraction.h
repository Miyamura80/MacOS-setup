#ifndef USAGEBAR_KEYCHAIN_INTERACTION_H
#define USAGEBAR_KEYCHAIN_INTERACTION_H
#include <Security/Security.h>
#include <stdbool.h>

OSStatus UsageBarKeychainIsUnlocked(bool * _Nonnull unlocked);
#endif
