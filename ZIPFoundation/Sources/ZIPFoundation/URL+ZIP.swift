//
//  URL+ZIP.swift
//  ZIPFoundation
//
//  Copyright © 2017-2025 Thomas Zoechling, https://www.peakstep.com and the ZIP Foundation project authors.
//  Released under the MIT License.
//
//  See https://github.com/weichsel/ZIPFoundation/blob/master/LICENSE for license information.
//

import Foundation

public extension URL {
    func isContained(in parentDirectoryURL: URL) -> Bool {
        parentDirectoryURL.resolvingContainedPath(path) != nil
    }

    func resolvingContainedPath(_ path: String) -> URL? {
        try? ExtractionRoot(self).targetURL(Data(path.utf8))
    }
}
