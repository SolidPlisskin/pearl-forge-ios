import PhotosUI
import SwiftUI

/// A small square of an avatar's picture.
struct AvatarThumbnail: View {
    let picture: Data?
    var size: CGFloat = 56

    var body: some View {
        Group {
            if let picture, let image = UIImage(data: picture) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "person.crop.square")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
                    .padding(size / 6)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size / 6))
    }
}

/// One avatar in a list: its picture and name, marked when videos start with it.
struct AvatarRow: View {
    let avatar: Avatar
    let picture: Data?
    var isDefault = false

    var body: some View {
        HStack(spacing: 14) {
            AvatarThumbnail(picture: picture)
            VStack(alignment: .leading, spacing: 2) {
                Text(avatar.name)
                    .foregroundStyle(.primary)
                if isDefault {
                    Text("Videos start with this one")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Settings › Video avatars › one avatar: rename it, change its picture,
/// make it the one videos start with, or remove it.
struct AvatarEditor: View {
    let avatarID: UUID
    let model: SettingsModel

    @State private var name = ""
    @State private var pickedPicture: PhotosPickerItem?
    @State private var error: String?
    @State private var confirmingRemove = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let avatar = model.avatar(avatarID) {
            form(avatar)
        } else {
            ContentUnavailableView("This avatar was removed", systemImage: "person.crop.square")
        }
    }

    private func form(_ avatar: Avatar) -> some View {
        Form {
            Section {
                HStack {
                    Spacer()
                    AvatarThumbnail(picture: model.avatarPictures[avatarID], size: 180)
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }
            Section("Name") {
                TextField("Name", text: $name)
                    .onSubmit(saveName)
                    .submitLabel(.done)
            }
            Section {
                PhotosPicker("Choose a different picture…", selection: $pickedPicture, matching: .images)
                if model.defaultAvatar?.id == avatarID {
                    Label("Videos start with this avatar", systemImage: "checkmark")
                        .foregroundStyle(.secondary)
                } else {
                    Button("Start videos with this avatar") {
                        model.defaultAvatarID = avatarID
                    }
                }
                Button("Remove avatar", role: .destructive) {
                    confirmingRemove = true
                }
            } footer: {
                if let error {
                    Text(error).foregroundStyle(.red)
                } else {
                    Text("Each pearl's Make video lets you pick any of your avatars; it starts on this one when it's the default. Videos already made stay as they are.")
                }
            }
        }
        .navigationTitle(avatar.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { name = avatar.name }
        .onDisappear(perform: saveName)
        .onChange(of: pickedPicture) { _, item in
            guard let item else { return }
            Task {
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else { return }
                    try model.replacePicture(of: avatarID, with: data)
                    error = nil
                } catch {
                    self.error = error.localizedDescription
                }
                pickedPicture = nil
            }
        }
        .confirmationDialog("Remove \(avatar.name)?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Remove avatar", role: .destructive) {
                do {
                    try model.removeAvatar(avatarID)
                    dismiss()
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } message: {
            Text("Its picture is deleted from this iPhone. Videos already made with it stay with their pearls.")
        }
    }

    private func saveName() {
        guard model.avatar(avatarID) != nil else { return }
        do {
            try model.renameAvatar(avatarID, to: name)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
