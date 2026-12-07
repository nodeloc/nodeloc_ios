//
//  TagLookModel.swift
//  nodeloc
//
//  The data half of a tag's look (see Components/TagLook.swift for how it is
//  drawn). It lives in the Foundation-only core because `NodeFlair` decodes
//  into it, and the core must build without SwiftUI — in NodelocKit, on Linux.
//

import Foundation

nonisolated struct TagLook: Codable, Sendable, Hashable {
    var color: String?
    var style: String?
    var icon: String?

    static let plain = TagLook(color: nil, style: nil, icon: nil)

    var isStyled: Bool { (color?.isEmpty == false) || (icon?.isEmpty == false) }
}
