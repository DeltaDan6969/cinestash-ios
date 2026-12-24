import SwiftUI

/// Shown on first launch: what Cinestash does, then straight into connecting storage.
struct OnboardingView: View {
    var onFinish: () -> Void
    @State private var page = 0
    @State private var addingSource = false

    private struct Page {
        let symbol: String
        let title: String
        let text: String
    }

    private let pages: [Page] = [
        Page(symbol: "play.rectangle.on.rectangle.fill", title: String(localized: "Your movies, beautifully"),
             text: String(localized: "Cinestash turns the videos in your own cloud storage into a library with posters, descriptions and seasons.")),
        Page(symbol: "cloud.fill", title: String(localized: "Plays from where they are"),
             text: String(localized: "Connect iCloud Drive, Google Drive, Dropbox, OneDrive, Box, MEGA, S3 or a WebDAV server. Nothing is uploaded anywhere.")),
        Page(symbol: "sparkles.tv.fill", title: String(localized: "Big-screen quality"),
             text: String(localized: "4K, HDR, Dolby Vision and Dolby Atmos, almost any file type, subtitles, AirPlay and Picture in Picture.")),
        Page(symbol: "hand.raised.fill", title: String(localized: "Private by design"),
             text: String(localized: "No accounts, no tracking, no ads. Your library and watch history stay on your devices.")),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                if page < pages.count - 1 {
                    Button("Skip") { withAnimation { page = pages.count - 1 } }
                        .foregroundStyle(.secondary)
                        .padding()
                }
            }
            .frame(height: 52)

            TabView(selection: $page) {
                ForEach(pages.indices, id: \.self) { index in
                    let item = pages[index]
                    VStack(spacing: 22) {
                        Spacer()
                        if index == 0 {
                            Image("Logo").resizable().scaledToFit().frame(width: 110, height: 110)
                                .clipShape(RoundedRectangle(cornerRadius: 26))
                                .accessibilityHidden(true)
                        } else {
                            Image(systemName: item.symbol)
                                .font(.system(size: 64, weight: .semibold))
                                .foregroundStyle(.orange.gradient)
                                .frame(height: 110)
                                .accessibilityHidden(true)
                        }
                        Text(item.title).font(.title.bold()).multilineTextAlignment(.center)
                        Text(item.text).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                        Spacer()
                        Spacer()
                    }
                    .accessibilityElement(children: .combine)
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))

            VStack(spacing: 12) {
                if page == pages.count - 1 {
                    Button { addingSource = true } label: {
                        Text("Connect Your Storage").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Look Around First") { onFinish() }
                        .font(.subheadline.weight(.semibold))
                } else {
                    Button { withAnimation { page += 1 } } label: {
                        Text("Continue").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .controlSize(.large)
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
            .frame(height: 130, alignment: .top)
        }
        .tint(.orange)
        .background(Color.black.ignoresSafeArea())
        .sheet(isPresented: $addingSource, onDismiss: onFinish) { AddSourceView() }
    }
}
