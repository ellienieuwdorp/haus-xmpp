import SwiftUI

// Shows what is about to be sent, one page each, to edit, caption and send. It depends on neither the app nor the share
// extension: items, caption and names come in through the request, and the result goes out through the actions.
struct MediaApprovalView: View {
    @State private var model: MediaApprovalModel
    @State private var typing = false
    @State private var barHeight: CGFloat = 160
    @State private var strokes: ImageEdit.Strokes?
    @State private var before = ImageEdit()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ request: MediaApprovalRequest, actions: MediaApprovalActions) {
        _model = State(initialValue: MediaApprovalModel(request, actions: actions))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MediaApprovalPages(model: model, locked: typing || model.sending, bottom: barHeight)
                .ignoresSafeArea(.keyboard)
                .accessibilityHidden(model.tool != nil)
            if typing {
                Color.black.opacity(0.5).ignoresSafeArea()
                    .onTapGesture { typing = false }
                    .accessibilityLabel("Done typing").accessibilityAddTraits(.isButton)
            }
            if model.tool == nil { bars.transition(.opacity) }
            tool.transition(.opacity)
            if model.sending, model.request.showsProgress { progress }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.tool)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: typing)
        .statusBarHidden()
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .shorteningDialog(model.offer) { model.answer($0, accepted: $1) }
        .alert(model.notice ?? "", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK", role: .cancel) { model.notice = nil }
        }
    }

    private var bars: some View {
        VStack(spacing: 0) {
            topBar.opacity(typing ? 0 : 1).allowsHitTesting(!typing).accessibilityHidden(typing)
            Spacer(minLength: 0)
            MediaApprovalBar(model: model, typing: $typing, open: open)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if !typing { barHeight = $0 } }
        }
        .disabled(model.sending)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { model.cancel() } label: {
                Image(systemName: model.request.returns ? "chevron.backward" : "xmark").font(.system(size: 17, weight: .semibold))
            }
                .buttonStyle(CircularGlassButtonStyle(diameter: 44, tinted: false))
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(model.request.returns ? "Back" : "Cancel").accessibilityIdentifier("approvalCancel")
            Spacer(minLength: 0)
            if !model.request.recipients.isEmpty {
                let names = model.request.recipients.formatted(.list(type: .and))
                Text(names)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                    .padding(.horizontal, 16).frame(minHeight: 44)
                    .glassEffect(.regular, in: Capsule())
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .accessibilityLabel("To \(names)").accessibilityIdentifier("approvalRecipients")
            }
        }
        .padding(.horizontal, 16).padding(.top, 8)
    }

    private func open(_ tool: MediaApprovalModel.Tool) {
        guard let photo = model.photo else { return }
        strokes = model.focused?.edit?.image?.strokes
        before = photo.current
        photo.drawingPreview = tool == .crop ? PhotoInk.upright(strokes, state: photo) : nil
        model.tool = tool
    }

    @ViewBuilder private var tool: some View {
        if let photo = model.photo {
            switch model.tool {
            case .crop:
                PhotoCropTool(state: photo) { apply(strokes, to: photo) } onCancel: {
                    photo.restore(before)
                    model.tool = nil
                }
                .background(Color.black.ignoresSafeArea())
            case .draw:
                PhotoDrawTool(state: photo, strokes: strokes) { apply($0, to: photo) } onCancel: { model.tool = nil }
                    .background(Color.black.ignoresSafeArea())
            case nil: EmptyView()
            }
        }
    }

    // The overlay covers the crop, so it is made again for either tool.
    private func apply(_ strokes: ImageEdit.Strokes?, to photo: PhotoEditState) {
        model.apply(photo.edit(drawing: PhotoInk.overlay(strokes, state: photo), strokes: strokes))
        model.tool = nil
    }

    private var progress: some View {
        let stage = model.preparing?.shown ?? AttachmentStage(.checking)
        return VStack(spacing: 20) {
            AttachmentStageProgress(stage: stage, position: model.position(of: stage))
                .foregroundStyle(.white).tint(.white)
                .accessibilityIdentifier("approvalStage")
            Button("Cancel") { model.stopSending() }
                .buttonStyle(.glass).frame(minHeight: 44)
                .accessibilityIdentifier("approvalStop")
        }
        .padding(28)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}
