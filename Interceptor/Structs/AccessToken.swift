//
//  AccessToken.swift
//  Interceptor
//
//  Created by devonly on 2025/08/14.
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import Foundation
import Mudmouth

struct AccessToken: Codable, Identifiable, @unchecked Sendable {
    /// ゲームのコンテンツID
    let contentId: ContentId
    /// ゲームトークン
    let gtoken: GameWebToken
    /// アクセストークン
    let accessToken: String
    /// 取得時間+有効期限
    let expiresIn: Date
    /// ホスト
    let host: String

    var id: String {
        host
    }

    var url: URL {
        .init(string: "com.nintendo.znca://znca/game/\(contentId.rawValue)")!
    }

    var isRefreshNeeded: Bool {
        gtoken.isRefreshNeeded
    }

    /// - Parameter capturedAt: 有効期限の起点。同じ記録から何度生成しても期限が延長されないようにする
    init(
        contentId: ContentId,
        host: String,
        gtoken: String,
        accessToken: String,
        timeInterval timeIntervalSinceNow: TimeInterval = 60 * 60 * 2,
        capturedAt: Date = .now,
    ) throws {
        self.contentId = contentId
        self.host = host
        self.gtoken = try .init(gtoken)
        self.accessToken = accessToken
        expiresIn = capturedAt.addingTimeInterval(timeIntervalSinceNow)
    }
}

extension AccessToken: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.contentId.rawValue == rhs.contentId.rawValue
            && lhs.host == rhs.host
            && lhs.accessToken == rhs.accessToken
            && lhs.expiresIn == rhs.expiresIn
            && lhs.gtoken.comparisonKey == rhs.gtoken.comparisonKey
    }
}

private extension GameWebToken {
    /// GameWebToken discards its raw string, so compare every decoded field instead.
    var comparisonKey: [AnyHashable] {
        [
            signature, header.alg, header.jku, header.kid, header.typ,
            payload.aud, payload.exp, payload.iat, payload.iss, payload.jti, payload.sub, payload.typ,
            payload.isChildRestricted, payload.membership.active, payload.links.networkServiceAccount.id,
        ]
    }
}
