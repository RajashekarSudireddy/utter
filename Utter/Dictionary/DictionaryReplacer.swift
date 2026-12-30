import Foundation
import os

struct DictionaryReplacer {
    struct Rule: Sendable {
        let term: String
        let replacement: String
    }

    /// Precompiled Unicode-aware case-insensitive Trie backed by `libutter_core`.
    struct Compiled: Sendable {
        private final class Handle: @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock()
            let rawValue: UInt64

            init(rawValue: UInt64) {
                self.rawValue = rawValue
            }

            func withLockedRaw<R>(_ body: (UInt64) -> R) -> R {
                lock.withLockUnchecked { body(rawValue) }
            }

            deinit {
                guard rawValue != 0 else { return }
                UtterCoreBridge.ensureThread()
                _ = utter_dictionary_free(rawValue)
            }
        }

        private let handle: Handle
        let isEmpty: Bool

        init(rules rawRules: [Rule]) {
            guard !rawRules.isEmpty else {
                self.handle = Handle(rawValue: 0)
                self.isEmpty = true
                return
            }
            UtterCoreBridge.ensureThread()
            let encoded = UtterCoreBridge.encodeRulePairs(rawRules)
            let rawHandle = UtterCoreBridge.withBytes(encoded) { ptr, len in
                utter_dictionary_compile(ptr, len)
            }
            if rawHandle == 0 {
                self.handle = Handle(rawValue: 0)
                self.isEmpty = true
            } else if utter_dictionary_is_empty(rawHandle) {
                _ = utter_dictionary_free(rawHandle)
                self.handle = Handle(rawValue: 0)
                self.isEmpty = true
            } else {
                self.handle = Handle(rawValue: rawHandle)
                self.isEmpty = false
            }
        }

        func replace(_ text: String) -> String {
            guard !text.isEmpty, !isEmpty else { return text }
            return handle.withLockedRaw { rawHandle in
                UtterCoreBridge.withUTF8(text) { ptr, len in
                    (try? UtterCoreBridge.callString(
                        initialCapacity: max(256, text.utf8.count + 256)
                    ) { outPtr, outLen, outHandle, outStatus in
                        utter_dictionary_replace(rawHandle, ptr, len, outPtr, outLen, outHandle, outStatus)
                    }) ?? text
                }
            }
        }
    }

    static func compile(_ rules: [Rule]) -> Compiled {
        Compiled(rules: rules)
    }

    /// Longest match wins; ties use dictionary order. Replacements never feed into other rules.
    static func replace(_ text: String, rules: [Rule]) -> String {
        guard !rules.isEmpty, !text.isEmpty else { return text }
        let encoded = UtterCoreBridge.encodeRulePairs(rules)
        return UtterCoreBridge.withBytes(encoded) { rulesPtr, rulesLen in
            UtterCoreBridge.withUTF8(text) { textPtr, textLen in
                (try? UtterCoreBridge.callString(
                    initialCapacity: max(256, text.utf8.count + 256)
                ) { outPtr, outLen, outHandle, outStatus in
                    utter_dictionary_replace_oneshot(
                        rulesPtr, rulesLen,
                        textPtr, textLen,
                        outPtr, outLen, outHandle, outStatus
                    )
                }) ?? text
            }
        }
    }
}
