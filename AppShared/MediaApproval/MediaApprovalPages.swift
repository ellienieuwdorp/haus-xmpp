import SwiftUI
import UIKit

struct MediaApprovalPages: View {
    let model: MediaApprovalModel
    let locked: Bool
    // How much the bars cover.
    let bottom: CGFloat
    @Environment(\.verticalSizeClass) private var height

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 20) {
                ForEach(model.items) { item in
                    MediaApprovalPage(model: model, item: item)
                        .containerRelativeFrame(.horizontal)
                        .padding(.top, height == .compact ? 8 : 64).padding(.bottom, bottom + 8)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne))
        .scrollPosition(id: Binding(get: { model.focus }, set: { if let id = $0 { model.focus = id } }))
        .scrollDisabled(locked || model.items.count < 2)
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("approvalPages")
    }
}

private struct MediaApprovalPage: View {
    let model: MediaApprovalModel
    let item: MediaApprovalItem

    private var content: MediaApprovalModel.Page? { model.page?.id == item.id ? model.page?.content : nil }
    private var position: String {
        guard model.items.count > 1, let index = model.items.firstIndex(where: { $0.id == item.id }) else { return "" }
        return ", \(index + 1) of \(model.items.count)"
    }

    var body: some View {
        ZStack {
            switch content {
            case .photo:
                if let image = model.shown { ZoomingPhoto(image: image).accessibilityElement().accessibilityLabel("Photo" + position) }
            case .animation(let frames):
                AnimationPage(frames: frames, still: model.previews[item.id]).accessibilityElement().accessibilityLabel("Animation" + position)
            case .video(_, let player): VideoPage(player: player, size: model.previews[item.id]?.size, label: "Video" + position)
            case .file(let name, let bytes): FilePage(name: name, bytes: bytes)
            case .failed(let reason):
                ContentUnavailableView("Can’t Open", systemImage: "exclamationmark.triangle", description: Text(reason))
            case nil:
                if let preview = model.previews[item.id] { PhotoStill(image: preview) }
                if let converting = model.converting, converting.id == item.id {
                    ConversionProgress(fraction: converting.fraction)
                } else if model.focus == item.id, model.previews[item.id] == nil {
                    LateSpinner()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("approvalPage")
    }
}

// Most files open before it would show.
private struct LateSpinner: View {
    @State private var late = false

    var body: some View {
        ProgressView().tint(.white).opacity(late ? 1 : 0).task {
            guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
            late = true
        }
    }
}

// A WebM video becomes one AVFoundation plays before its page opens, which can take a while.
private struct ConversionProgress: View {
    let fraction: Double

    var body: some View {
        AttachmentStageProgress(stage: AttachmentStage(.converting, fraction: fraction), width: 160)
            .foregroundStyle(.white).tint(.white)
            .padding(.horizontal, 20).padding(.vertical, 14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct PhotoStill: View {
    let image: UIImage

    var body: some View {
        Image(uiImage: image).resizable().scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct AnimationPage: View {
    let frames: AnimatedImageFrames
    let still: UIImage?
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image = image ?? still { PhotoStill(image: image) }
        }
        .task {
            image = await frames.frame(0).map { UIImage(cgImage: $0.image) } ?? still
            guard AnimatedImagePlayback.startsByItself else { return }
            await AnimatedImagePlayback.play(frames) { image = UIImage(cgImage: $0) }
        }
    }
}

private struct VideoPage: View {
    let player: TrimPlayer
    // The picture's own shape, for its corners.
    let size: CGSize?
    let label: String

    var body: some View {
        PlayerSurface(player: player.player)
            .aspectRatio(size.map { $0.width / max($0.height, 1) }, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: size == nil ? 0 : 16, style: .continuous))
            .accessibilityHidden(true)
            .overlay {
                if !player.playing {
                    Image(systemName: "play.fill").font(.system(size: 26)).foregroundStyle(.white)
                        .frame(width: 68, height: 68)
                        .glassEffect(.regular, in: Circle())
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { player.toggle() }
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(player.playing ? "Playing" : "Paused")
            .accessibilityAddTraits(.startsMediaSession)
            .accessibilityAction { player.toggle() }
            .accessibilityIdentifier("trimPlay")
    }
}

private struct FilePage: View {
    let name: String
    let bytes: Int?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.fill").font(.system(size: 64)).foregroundStyle(.tint)
            Text(name).font(.headline).foregroundStyle(.white).multilineTextAlignment(.center).lineLimit(3).truncationMode(.middle)
            if let bytes {
                Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)).font(.subheadline).foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(32)
        .accessibilityElement(children: .combine)
    }
}

// A pinch or a double tap looks closer; at its smallest the pages take the drag.
private struct ZoomingPhoto: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomView { ZoomView() }

    func updateUIView(_ view: ZoomView, context: Context) { view.show(image) }

    final class ZoomView: UIScrollView, UIScrollViewDelegate {
        private let photo = UIImageView()
        private var laidOut = CGSize.zero

        init() {
            super.init(frame: .zero)
            delegate = self
            maximumZoomScale = 5
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            backgroundColor = .clear
            photo.layer.cornerRadius = 16
            photo.layer.cornerCurve = .continuous
            photo.clipsToBounds = true
            photo.layer.minificationFilter = .trilinear
            addSubview(photo)
            let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func show(_ image: UIImage) {
            guard photo.image !== image else { return }
            photo.image = image
            laidOut = .zero
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != laidOut, let size = photo.image?.size, size.width > 0, size.height > 0 {
                laidOut = bounds.size
                zoomScale = 1
                let scale = min(bounds.width / size.width, bounds.height / size.height)
                photo.frame = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
                contentSize = photo.frame.size
            }
            centre()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { centre() }

        private func centre() {
            photo.center = CGPoint(x: max(contentSize.width, bounds.width) / 2, y: max(contentSize.height, bounds.height) / 2)
        }

        @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
            guard zoomScale == 1 else { return setZoomScale(1, animated: true) }
            let point = tap.location(in: photo), side = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
            zoom(to: CGRect(x: point.x - side.width / 2, y: point.y - side.height / 2, width: side.width, height: side.height), animated: true)
        }
    }
}
