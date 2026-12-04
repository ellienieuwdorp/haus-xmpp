import PhotosUI
import SwiftUI

// The account's picture as a menu: choose one, or remove it.
struct OwnPictureMenu: View {
    let model: AppModel
    let avatar: ChatAvatar
    @State private var choosingPhoto = false
    @State private var choosingFile = false
    @State private var photo: PhotosPickerItem?
    @State private var changing = false

    private var hasPicture: Bool { model.avatars[model.accountID] != nil }

    var body: some View {
        Menu {
            Button("Choose Photo…", systemImage: "photo.on.rectangle") { choosingPhoto = true }
            Button("Choose File…", systemImage: "folder") { choosingFile = true }
            if hasPicture {
                Button("Remove Picture", systemImage: "trash", role: .destructive) { change(nil) }
            }
        } label: {
            avatar
                .overlay { if changing { Circle().fill(.black.opacity(0.4)).overlay { ProgressView().tint(.white) } } }
                .overlay(alignment: .bottomTrailing) { badge }
                .contentShape(Circle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .disabled(changing || !model.session.isReady)
        .accessibilityLabel(hasPicture ? "Change picture" : "Add picture")
        .accessibilityIdentifier("ownPicture")
        .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            change {
                guard let data = try await item.loadTransferable(type: Data.self) else { throw OwnPicture.Failure.unreadable }
                return data
            }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            change {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return try Data(contentsOf: url, options: .mappedIfSafe)
            }
        }
    }

    private var badge: some View {
        Image(systemName: "camera.fill").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(.gray, in: Circle())
            .overlay { Circle().strokeBorder(.background, lineWidth: 2) }
            .offset(x: 4, y: 4)
            .accessibilityHidden(true)
    }

    private func change(_ load: (@Sendable () async throws -> Data)?) {
        changing = true
        Task {
            await model.setOwnPicture(load)
            changing = false
        }
    }
}

struct OwnNameRow: View {
    let model: AppModel
    @State private var editing = false
    @State private var name = ""

    var body: some View {
        Button {
            name = model.ownName ?? ""
            editing = true
        } label: {
            LabeledContent("Name") { Text(model.ownName ?? "None").foregroundStyle(.secondary) }
        }
        .foregroundStyle(.primary)
        .listRowButton()
        .disabled(!model.session.isReady)
        .accessibilityIdentifier("ownName")
        .alert("Name", isPresented: $editing) {
            TextField("Name", text: $name)
                .textContentType(.name)
                .accessibilityIdentifier("ownNameField")
            Button("Cancel", role: .cancel) {}
            Button("Save") { Task { await model.setOwnName(name) } }
        } message: {
            Text("Your contacts see this name.")
        }
        .task(id: model.session.isReady) { await model.loadOwnName() }
    }
}
