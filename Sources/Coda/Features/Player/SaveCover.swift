#if os(iOS)
import Foundation
import Photos
import UIKit

/// 把歌曲封面存进系统相册。入口：播放页「更多」菜单与歌曲长按菜单的「保存封面」。
/// 先按封面原地址拉原图存；原图格式系统不认（如 WebP）时，
/// 退回用已解码的图片转成 PNG 再存。
enum SaveCover {
    static func save(track: Track) {
        guard let picUrl = track.album.picUrl, let url = URL(string: picUrl) else {
            Task { @MainActor in ToastCenter.shared.show("这首歌没有封面") }
            return
        }
        Task { @MainActor in
            var saved = false
            if let (data, response) = try? await URLSession.shared.data(from: url),
               (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty {
                saved = await store(data)
            }
            if !saved, let image = await ImageCache.shared.image(for: url),
               let png = image.pngData() {
                saved = await store(png)
            }
            ToastCenter.shared.show(saved ? "封面已保存到相册" : "封面保存失败")
        }
    }

    /// 申请「仅添加」相册权限后写入一张图。权限被拒时返回 false 并给出提示。
    private static func store(_ data: Data) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            await MainActor.run { ToastCenter.shared.show("没有相册权限，去系统设置里允许一下") }
            return false
        }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, data: data, options: nil)
                } completionHandler: { _, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
            return true
        } catch {
            return false
        }
    }
}
#endif
