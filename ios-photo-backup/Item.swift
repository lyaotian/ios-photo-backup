//
//  Item.swift
//  ios-photo-backup
//
//  Created by Yaotian on 2026/12/12.
//

import Foundation
import SwiftData

@Model
final class Item {
    var timestamp: Date
    
    init(timestamp: Date) {
        self.timestamp = timestamp
    }
}
