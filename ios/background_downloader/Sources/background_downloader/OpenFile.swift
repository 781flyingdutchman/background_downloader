//
//  OpenFile.swift
//  background_downloader
//
//  Created on 4/27/23.
//

import Foundation
import MobileCoreServices
import UIKit
import os.log
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// Returns `true` if `filePath` resolves inside protected container metadata directories
/// (`Library/Preferences`, `nsurlsessiond`, or `backgroundDownloader*` Localstore collections).
func isProtectedContainerPath(_ filePath: String) -> Bool {
    let resolved = canonicalPath(for: URL(fileURLWithPath: filePath))
    let components = resolved.split(separator: "/").map(String.init)
    if components.contains(where: { $0.hasPrefix("backgroundDownloader") }) {
        return true
    }
    if let libDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first {
        let prefsUrl = libDir.appendingPathComponent("Preferences", isDirectory: true)
        let sessionCacheUrl = libDir
            .appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent("com.apple.nsurlsessiond", isDirectory: true)
        let fileUrl = URL(fileURLWithPath: resolved)
        if isDirectoryURL(fileUrl, withinOrEqual: prefsUrl) ||
            isDirectoryURL(fileUrl, withinOrEqual: sessionCacheUrl) {
            return true
        }
    }
    return false
}

///
func doOpenFile(filePath: String, mimeType: String?) -> Bool {
    if isProtectedContainerPath(filePath) {
        os_log("Refusing to open protected internal container file: %@", log: log, type: .error, filePath)
        return false
    }
    let fileUrl = URL(fileURLWithPath: filePath)
    let documentInteractionController = UIDocumentInteractionController(url: fileUrl)
    let delegate = DocumentInteractionControllerDelegate()
    documentInteractionController.delegate = delegate
    if (mimeType != nil) {
        if #available(iOS 14.0, *) {
            if let type = UTType(mimeType: mimeType!) {
                documentInteractionController.uti = type.identifier
            }
        } else {
            if let uti = UTTypeCreatePreferredIdentifierForTag(kUTTagClassMIMEType, mimeType! as NSString, nil)?.takeRetainedValue()
            {
                documentInteractionController.uti = uti as String
            }
        }
    }
    guard let rootVC = getRootViewController(), let view = rootVC.view
    else {
        return false
    }
    if !documentInteractionController.presentPreview(animated: true) {
        documentInteractionController.presentOpenInMenu(from: view.bounds, in: view, animated: true)
        return true
    }
    return true
}

class DocumentInteractionControllerDelegate: NSObject, UIDocumentInteractionControllerDelegate {
    
    func documentInteractionControllerViewControllerForPreview(_ controller: UIDocumentInteractionController) -> UIViewController {
        return getRootViewController() ?? UIViewController()
    }
}
