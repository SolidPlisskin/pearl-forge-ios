import Foundation
import UIKit

/// One of your video avatars: a name, such as "Office" or "Casual", and a
/// picture that's animated to speak a pearl.
struct Avatar: Codable, Identifiable, Equatable, Hashable {
    var id: UUID
    var name: String
}

/// Your video avatars, kept on this iPhone: a list in Avatars/avatars.json
/// and each picture beside it as <id>.jpg, in Application Support.
enum AvatarStore {
    private static var folder: URL {
        URL.applicationSupportDirectory.appending(path: "Avatars")
    }

    private static var listURL: URL {
        folder.appending(path: "avatars.json")
    }

    /// Where the one avatar picture lived before there could be several.
    private static var oldPictureURL: URL {
        URL.applicationSupportDirectory.appending(path: "AvatarPicture.jpg")
    }

    private static func pictureURL(_ id: UUID) -> URL {
        folder.appending(path: "\(id.uuidString).jpg")
    }

    /// Your avatars in the order you added them. The first time, the single
    /// picture from earlier versions becomes an avatar called "My avatar".
    static func load() -> [Avatar] {
        if let data = try? Data(contentsOf: listURL),
           let avatars = try? JSONDecoder().decode([Avatar].self, from: data) {
            return avatars.filter { FileManager.default.fileExists(atPath: pictureURL($0.id).path) }
        }
        guard FileManager.default.fileExists(atPath: oldPictureURL.path) else { return [] }
        let avatar = Avatar(id: UUID(), name: "My avatar")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: oldPictureURL, to: pictureURL(avatar.id))
            try save([avatar])
            return [avatar]
        } catch {
            return []
        }
    }

    static func save(_ avatars: [Avatar]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(avatars).write(to: listURL, options: .atomic)
    }

    static func picture(of id: UUID) -> Data? {
        try? Data(contentsOf: pictureURL(id))
    }

    /// Saves a picture for an avatar as a JPEG no bigger than 1280 pixels on
    /// its longer side, plenty for a 720p video.
    static func savePicture(_ data: Data, for id: UUID) throws {
        guard let image = UIImage(data: data) else {
            throw PipelineError(message: "That picture couldn't be opened. Try saving it again as a photo.")
        }
        let longest = max(image.size.width, image.size.height)
        let scale = min(1, 1280 / max(longest, 1))
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let jpeg = resized.jpegData(compressionQuality: 0.9) else {
            throw PipelineError(message: "That picture couldn't be saved.")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try jpeg.write(to: pictureURL(id), options: .atomic)
    }

    static func removePicture(of id: UUID) {
        try? FileManager.default.removeItem(at: pictureURL(id))
    }
}
