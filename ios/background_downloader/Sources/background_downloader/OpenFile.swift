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
    if let appSupportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
        let sqliteDirUrl = appSupportDir.appendingPathComponent("background_downloader", isDirectory: true)
        let fileUrl = URL(fileURLWithPath: resolved)
        if isDirectoryURL(fileUrl, withinOrEqual: sqliteDirUrl) {
            return true
        }
    }
    return false
}

private var activeInteractionController: UIDocumentInteractionController?
private var activeInteractionDelegate: DocumentInteractionControllerDelegate?

///
func doOpenFile(filePath: String, mimeType: String?, securityScopedUrl: URL? = nil) -> Bool {
    if isProtectedContainerPath(filePath) {
        os_log("Refusing to open protected internal container file: %@", log: log, type: .error, filePath)
        return false
    }
    let fileUrl = URL(fileURLWithPath: filePath)
    let didStartAccess = securityScopedUrl?.startAccessingSecurityScopedResource() ?? false
    let documentInteractionController = UIDocumentInteractionController(url: fileUrl)
    let delegate = DocumentInteractionControllerDelegate(
        securityScopedUrl: didStartAccess ? securityScopedUrl : nil
    )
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
        if didStartAccess {
            securityScopedUrl?.stopAccessingSecurityScopedResource()
        }
        return false
    }
    activeInteractionController = documentInteractionController
    activeInteractionDelegate = delegate
    if !documentInteractionController.presentPreview(animated: true) {
        let presented = documentInteractionController.presentOpenInMenu(from: view.bounds, in: view, animated: true)
        if !presented {
            activeInteractionController = nil
            activeInteractionDelegate = nil
            if didStartAccess {
                securityScopedUrl?.stopAccessingSecurityScopedResource()
            }
            return false
        }
    }
    return true
}

class DocumentInteractionControllerDelegate: NSObject, UIDocumentInteractionControllerDelegate {
    private var securityScopedUrl: URL?

    init(securityScopedUrl: URL? = nil) {
        self.securityScopedUrl = securityScopedUrl
        super.init()
    }

    func documentInteractionControllerViewControllerForPreview(_ controller: UIDocumentInteractionController) -> UIViewController {
        return getRootViewController() ?? UIViewController()
    }

    func documentInteractionControllerDidEndPreview(_ controller: UIDocumentInteractionController) {
        cleanup()
    }

    func documentInteractionControllerDidDismissOpenInMenu(_ controller: UIDocumentInteractionController) {
        cleanup()
    }

    private func cleanup() {
        securityScopedUrl?.stopAccessingSecurityScopedResource()
        securityScopedUrl = nil
        if activeInteractionDelegate === self {
            activeInteractionController = nil
            activeInteractionDelegate = nil
        }
    }
}
