import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// UIKit 文档选择器封装。
///
/// 为什么不用 SwiftUI 的 `.fileImporter`：
/// 本工程实测「点了文件没反应」——选择器能弹出来，但选中文件后回调不回来（表现和
/// `.fileImporter` 挂在会被重建的子视图上、回调闭包丢失一致）。这里换成
/// `UIDocumentPickerViewController`：
///   * `asCopy: true` 让系统把文件直接拷进本 App 沙盒，返回的 URL 不需要
///     security-scoped 权限就能读，绕开 iCloud 未下载 / 权限握手失败这类静默失败；
///   * 类型给 `[.item, .data]`，`.item` 是所有文件的基类，`.bin` / `.ntm` 这种
///     系统不认识的动态 UTI 也不会被置灰。
struct DocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [UTType.item, UTType.data]
        let controller = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        controller.allowsMultipleSelection = false
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
        // 无需更新：选择器内容由系统维护。
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (URL) -> Void
        private let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                onCancel()
                return
            }
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
