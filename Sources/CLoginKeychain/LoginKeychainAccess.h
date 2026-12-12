#pragma once

#include <Security/Security.h>

// The existing file-based login Keychain uses per-executable ACLs. SecItem
// supports that store, but selecting its file and creating those ACLs still
// require SecKeychain APIs. Keep the exception local to those operations.
// https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static inline OSStatus MROpenNoninteractiveKeychain(
    const char *path, SecKeychainRef * CF_RETURNS_RETAINED result
) {
    OSStatus status = SecKeychainSetUserInteractionAllowed(false);
    return status == errSecSuccess ? SecKeychainOpen(path, result) : status;
}

static inline OSStatus MRCreateTrustedApplication(
    const char *path, SecTrustedApplicationRef * CF_RETURNS_RETAINED result
) {
    return SecTrustedApplicationCreateFromPath(path, result);
}

static inline OSStatus MRCreateAccess(
    CFStringRef label, CFArrayRef applications, SecAccessRef * CF_RETURNS_RETAINED result
) {
    return SecAccessCreate(label, applications, result);
}

static inline CFArrayRef MRCopyDecryptACLs(SecAccessRef access) CF_RETURNS_RETAINED {
    return SecAccessCopyMatchingACLList(access, kSecACLAuthorizationDecrypt);
}

static inline OSStatus MRRestrictDecryptACL(SecACLRef acl, CFArrayRef applications, CFStringRef label) {
    return SecACLSetContents(acl, applications, label, kSecKeychainPromptRequirePassphase);
}

#pragma clang diagnostic pop
