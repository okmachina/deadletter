/// The JMAP Session resource (RFC 8620 §2).
public enum Session {
    public static func object(username: String, accountID: String, baseURL: String, state: String = "fm1") -> JSON {
        let accountCapabilities: JSON = [
            Capability.core: [:],
            Capability.mail: [
                "maxMailboxesPerEmail": .null,
                "maxMailboxDepth": 10,
                "maxSizeMailboxName": 255,
                "maxSizeAttachmentsPerEmail": .int(Limits.maxSizeUpload),
                "emailQuerySortOptions": ["receivedAt", "sentAt", "size", "from", "to", "subject", "hasKeyword"],
                "mayCreateTopLevelMailbox": true,
            ],
            Capability.submission: [
                "maxDelayedSend": 0,
                "submissionExtensions": [:],
            ],
            Capability.vacationResponse: [:],
        ]
        return [
            "capabilities": [
                Capability.core: [
                    "maxSizeUpload": .int(Limits.maxSizeUpload),
                    "maxConcurrentUpload": .int(Limits.maxConcurrentUpload),
                    "maxSizeRequest": .int(Limits.maxSizeRequest),
                    "maxConcurrentRequests": .int(Limits.maxConcurrentRequests),
                    "maxCallsInRequest": .int(Int64(Limits.maxCallsInRequest)),
                    "maxObjectsInGet": .int(Int64(Limits.maxObjectsInGet)),
                    "maxObjectsInSet": .int(Int64(Limits.maxObjectsInSet)),
                    "collationAlgorithms": ["i;ascii-casemap", "i;unicode-casemap"],
                ],
                Capability.mail: [:],
                Capability.submission: [:],
                Capability.vacationResponse: [:],
            ],
            "accounts": [
                accountID: [
                    "name": .string(username),
                    "isPersonal": true,
                    "isReadOnly": false,
                    "accountCapabilities": accountCapabilities,
                ],
            ],
            "primaryAccounts": [
                Capability.mail: .string(accountID),
                Capability.submission: .string(accountID),
                Capability.vacationResponse: .string(accountID),
            ],
            "username": .string(username),
            "apiUrl": .string("\(baseURL)/jmap/api"),
            "downloadUrl": .string("\(baseURL)/jmap/download/{accountId}/{blobId}/{name}?type={type}"),
            "uploadUrl": .string("\(baseURL)/jmap/upload/{accountId}/"),
            "eventSourceUrl": .string("\(baseURL)/jmap/eventsource?types={types}&closeafter={closeafter}&ping={ping}"),
            "state": .string(state),
        ]
    }
}
