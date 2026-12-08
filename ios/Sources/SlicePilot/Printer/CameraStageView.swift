//
//  CameraStageView.swift
//
//  Interactive camera viewer + fullscreen viewer (`PrinterScreen.kt:431` &
//  `PrintScreens.kt:1181 CameraStage`):
//  - Renders live LAN MJPEG frames (`frameData`) OR Elegoo Cloud Agora RTC video (`rtcView`)
//  - Reparents one shared `UIView` cleanly between inline card and fullscreen without restarting RTC
//  - Pinch-to-zoom (1x...4x), pan when zoomed, double-tap to reset
//  - Shutter snapshot button (saves JPEG to Documents/PrinterPhotos) and Fullscreen viewer
//

import SliceKit
import SwiftUI
import UIKit

/// Container UIView that adopts a shared Agora RTC video view and keeps its frame synced on layout.
private final class RtcHostContainerView: UIView {
    weak var hostedView: UIView?

    override func layoutSubviews() {
        super.layoutSubviews()
        if let hostedView, hostedView.superview === self, hostedView.frame != bounds {
            hostedView.frame = bounds
            hostedView.setNeedsLayout()
        }
    }
}

/// Hosts a shared `UIView` (Agora RTC remote video canvas) inside SwiftUI, mirroring Android's
/// `SharedAndroidView` so toggling fullscreen never tears down or restarts the video stream.
struct SharedRtcVideoView: UIViewRepresentable {
    let rtcView: UIView

    func makeUIView(context: Context) -> UIView {
        let container = RtcHostContainerView()
        container.backgroundColor = .black
        container.clipsToBounds = true
        attach(rtcView, to: container)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let container = uiView as? RtcHostContainerView else { return }
        attach(rtcView, to: container)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
        guard let container = uiView as? RtcHostContainerView else { return }
        if let hosted = container.hostedView, hosted.superview === container {
            hosted.removeFromSuperview()
        }
        container.hostedView = nil
    }

    private func attach(_ hosted: UIView, to container: RtcHostContainerView) {
        if hosted.superview !== container {
            hosted.removeFromSuperview()
            hosted.translatesAutoresizingMaskIntoConstraints = true
            hosted.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            hosted.frame = container.bounds
            container.addSubview(hosted)
            hosted.setNeedsLayout()
            hosted.layoutIfNeeded()
        } else if hosted.frame != container.bounds {
            hosted.frame = container.bounds
            hosted.setNeedsLayout()
        }
        container.hostedView = hosted
    }
}

struct CameraStageView: View {
    let frameData: Data?
    var rtcView: UIView? = nil
    var videoReady: Bool = true
    var interactiveZoom: Bool = true

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let frameData, let uiImage = UIImage(data: frameData) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(scale)
                        .offset(offset)
                } else if let rtcView {
                    SharedRtcVideoView(rtcView: rtcView)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(scale)
                        .offset(offset)
                    if !videoReady {
                        VStack(spacing: 8) {
                            ProgressView()
                                .tint(.white.opacity(0.85))
                                .controlSize(.small)
                            Text("Waiting for printer video…")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(interactiveZoom ? zoomGesture : nil)
            .simultaneousGesture(interactiveZoom && scale > 1.01 ? panGesture(in: geo.size) : nil)
            .onTapGesture(count: 2) {
                guard interactiveZoom else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    if scale > 1.05 {
                        scale = 1.0
                        lastScale = 1.0
                        offset = .zero
                        lastOffset = .zero
                    } else {
                        scale = 2.0
                        lastScale = 2.0
                    }
                }
            }
            .clipped()
        }
    }

    private var zoomGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                let next = min(4.0, max(1.0, lastScale * value))
                scale = next
                if next <= 1.01 {
                    offset = .zero
                    lastOffset = .zero
                }
            }
            .onEnded { _ in
                lastScale = scale
            }
    }

    private func panGesture(in size: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { value in
                let maxX = max(0, (size.width * (scale - 1)) / 2)
                let maxY = max(0, (size.height * (scale - 1)) / 2)
                let nx = min(maxX, max(-maxX, lastOffset.width + value.translation.width))
                let ny = min(maxY, max(-maxY, lastOffset.height + value.translation.height))
                offset = CGSize(width: nx, height: ny)
            }
            .onEnded { _ in
                lastOffset = offset
            }
    }
}

struct CameraOverlayControls: View {
    @ObservedObject var vm: PrinterViewModel
    var surface: CameraSurface? = nil
    var showFullscreenButton: Bool = true
    @State private var shutterFlash: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            if shutterFlash {
                Text("Saved")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.65), in: Capsule())
                    .transition(.opacity)
            }

            Button {
                let generator = UIImpactFeedbackGenerator(style: .medium)
                generator.prepare()
                vm.captureCameraSnapshot { savedURL in
                    guard savedURL != nil else { return }
                    generator.impactOccurred()
                    withAnimation(.easeInOut(duration: 0.15)) { shutterFlash = true }
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation(.easeInOut(duration: 0.2)) { shutterFlash = false }
                    }
                }
            } label: {
                Image(systemName: "camera.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .background(Color.black.opacity(0.55), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!vm.hasLiveCameraPicture)
            .accessibilityLabel("Take photo")

            if showFullscreenButton {
                Button {
                    vm.openCameraFull(from: surface)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 42, height: 42)
                        .background(Color.black.opacity(0.55), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Full screen camera")
            }
        }
    }
}

struct CameraFullscreenView: View {
    @ObservedObject var vm: PrinterViewModel
    var onDismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if vm.cameraFrameData != nil || vm.cameraRtcView != nil {
                CameraStageView(
                    frameData: vm.cameraFrameData,
                    rtcView: vm.cameraRtcView,
                    videoReady: vm.cameraVideoReady,
                    interactiveZoom: true
                )
                .ignoresSafeArea()
            } else if let err = vm.cameraError {
                VStack(spacing: 10) {
                    Image(systemName: "video.slash")
                        .font(.system(size: 32))
                        .foregroundStyle(.white.opacity(0.75))
                    Text(err)
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button("Retry camera") { vm.startCamera(force: true) }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.BrandCyan)
                        .padding(.top, 4)
                }
            } else {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("Starting the camera…")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }

            VStack {
                HStack(spacing: 12) {
                    Button {
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(Color.black.opacity(0.6), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close camera")

                    if let printer = vm.selectedPrinter {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(vm.hasLiveCameraPicture ? Color.MossGreen : Color.LanternGold)
                                    .frame(width: 8, height: 8)
                                Text(printer.name.isEmpty ? printer.model : printer.name)
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                            if let status = vm.printStatus, status.live {
                                Text("Nozzle \(status.nozzleTemp.round1())° · Bed \(status.bedTemp.round1())°\(status.printing ? " · \(status.progress)%" : "")")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.8))
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.55), in: Capsule())
                    }

                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                HStack {
                    if let url = vm.activeCameraURL {
                        Text(url)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                    Spacer()
                    CameraOverlayControls(vm: vm, showFullscreenButton: false)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
        }
    }
}
