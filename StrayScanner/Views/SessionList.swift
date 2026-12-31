//
//  SessionList.swift
//  Stray Scanner
//
//  Created by Kenneth Blomqvist on 11/15/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//

import SwiftUI
import CoreData
import UniformTypeIdentifiers

class SessionListViewModel: ObservableObject {
    private var dataContext: NSManagedObjectContext?
    @Published var sessions: [Recording] = []

    init() {
        guard let appDelegate = UIApplication.shared.delegate as? AppDelegate else { return }
        dataContext = appDelegate.persistentContainer.viewContext
        self.sessions = []
        NotificationCenter.default.addObserver(self, selector: #selector(sessionsChanged), name: NSNotification.Name("sessionsChanged"), object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func fetchSessions() {
        let request = NSFetchRequest<NSManagedObject>(entityName: "Recording")
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: false)]
        do {
            let fetched: [NSManagedObject] = try dataContext?.fetch(request) ?? []
            sessions = fetched.map { session in
                return session as! Recording
            }

        } catch let error as NSError {
            print("Something went wrong. Error: \(error), \(error.userInfo)")
        }
    }

    @objc func sessionsChanged() {
        fetchSessions()
    }

}

struct SessionList: View {
    @ObservedObject var viewModel = SessionListViewModel()
    @State private var showingInfo = false
    @State private var showingSettings = false

    var body: some View {
        ZStack {
        Color.black
        .ignoresSafeArea()
        NavigationView {
            VStack(alignment: .leading) {
                HStack {
                    Text("Recordings")
                        .foregroundColor(Color("TextColor"))
                        .font(.largeTitle)
                        .fontWeight(.bold)
                        .multilineTextAlignment(.center)
                        .padding([.top, .leading], 15.0)
                    Spacer()
                    Button(action: {
                        showingSettings.toggle()
                    }, label: {
                        Image(systemName: "gearshape")
                            .resizable()
                            .frame(width: 25, height: 25, alignment: .center)
                            .padding(.top, 17)
                            .padding(.trailing, 12)
                            .foregroundColor(Color("TextColor"))
                    })
                    .accessibilityLabel("Settings")
                    .sheet(isPresented: $showingSettings) {
                        SettingsView()
                    }
                    Button(action: {
                        showingInfo.toggle()
                    }, label: {
                        Image(systemName: "info.circle")
                            .resizable()
                            .frame(width: 25, height: 25, alignment: .center)
                            .padding(.top, 17)
                            .padding(.trailing, 20)
                            .foregroundColor(Color("TextColor"))
                    }).sheet(isPresented: $showingInfo) {
                        InformationView()
                    }
                }

                if !viewModel.sessions.isEmpty {
                    List {
                        ForEach(Array(viewModel.sessions.enumerated()), id: \.element) { i, recording in
                            NavigationLink(destination: SessionDetailView(recording: recording)) {
                                SessionRow(session: recording)
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                    Spacer()
                } else {
                    Spacer()
                    Text("No recorded sessions. Record one, and it will appear here.")
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 50.0)
                }
                HStack {
                    Spacer()
                    NavigationLink(destination: NewSessionView(), label: {
                        Text("Record new session")
                            .font(.title3)
                            .padding(20)
                            .background(Color("TextColor"))
                            .foregroundColor(Color("LightColor"))
                            .cornerRadius(35)
                            .padding(20)
                    })
                    Spacer()
                }
                if (viewModel.sessions.isEmpty) {
                    Spacer()
                }
            }
            .navigationBarHidden(true)
            .background(Color("BackgroundColor").ignoresSafeArea())
            .onAppear {
                DispatchQueue.main.async {
                    viewModel.fetchSessions()
                }
                FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).forEach({ url in
                    let relative = url.relativeString
                    print("relative url: \(relative)")
                })
                let delegate = UIApplication.shared.delegate as! AppDelegate
                delegate.appDaemon?.removeDeletedEntries()
        }
        }
        .background(Color("BackgroundColor").edgesIgnoringSafeArea(.all))
        }
    }
}

/// Where captures are saved (chosen once; every capture after that goes there without asking),
/// and how the LiDAR photo depth is taken.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(LiDARSettings.unfilteredKey) private var unfiltered = true
    @AppStorage(LiDARSettings.photosKey) private var photos = LiDARSettings.defaultPhotos
    @AppStorage(CloseupSetting.key) private var closeupOn = true
    @AppStorage(ArkitReferenceSetting.key) private var arkitOn = true
    @State private var folderName = CaptureStorage.chosenFolderName
    @State private var picking = false
    @State private var message: String?
    @State private var problem = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Label(folderName ?? "This iPhone (AVF Depth > captures)",
                          systemImage: folderName == nil ? "iphone" : "folder")
                        .accessibilityIdentifier("captureFolder")
                    Button("Choose folder (On My iPhone or iCloud Drive)") { picking = true }
                    if folderName != nil {
                        Button("Save on this iPhone instead") {
                            CaptureStorage.useAppFolder()
                            folderName = nil
                            message = nil
                        }
                    }
                    if let message {
                        Text(message)
                            .font(.footnote)
                            .foregroundColor(problem ? .red : .green)
                    }
                } header: {
                    Text("Save captures to")
                } footer: {
                    Text("""
                    Every capture is saved only in this folder: the photo, and the depth zip, which also \
                    holds a copy of the photo, so sharing the zip alone sends the whole capture.

                    iOS lets apps choose folders only in On My iPhone and iCloud Drive; OneDrive and other \
                    providers are greyed out. To get captures to OneDrive or Teams, share the _depth.zip \
                    files from the Files app.

                    If the folder cannot be written, that capture is saved on this iPhone instead and the \
                    capture screen says so.
                    """)
                }
                Section {
                    Toggle("Unfiltered depth (raw)", isOn: $unfiltered)
                        .accessibilityIdentifier("unfilteredDepth")
                    VStack(alignment: .leading) {
                        Text("Photos per capture")
                        Picker("Photos per capture", selection: $photos) {
                            ForEach(LiDARSettings.photoChoices, id: \.self) { n in
                                Text("\(n)").tag(n)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("photosPerCapture")
                    }
                } header: {
                    Text("LiDAR photo depth")
                } footer: {
                    Text("""
                    Unlike 3d_exporter (ARKit depth, 256 x 192), this app saves the depth of AVFoundation \
                    LiDAR photos (768 x 576), one depth map per photo of the burst. Unfiltered depth leaves \
                    holes where the LiDAR is unsure; filtered depth fills and smooths them.
                    """)
                }
                Section {
                    Toggle("Close-up after each photo", isOn: $closeupOn)
                        .accessibilityIdentifier("closeupToggle")
                    Toggle("ARKit reference pass", isOn: $arkitOn)
                        .accessibilityIdentifier("arkitReferenceToggle")
                        .disabled(!closeupOn)
                } header: {
                    Text("Close-up step")
                } footer: {
                    Text("""
                    After the photos, tap the wound centre and drag to its edge, then move the iPhone \
                    slowly toward the circle. The app follows the wound in the camera image and records \
                    streamed LiDAR depth (unfiltered, about 15 a second) and a short video until the wound \
                    is covered (or about 8 seconds), then saves everything in the same depth zip. Tap Skip \
                    to save the photos alone, or Done to stop early.

                    ARKit reference pass: after a close-up, the app switches to ARKit. Move back to about \
                    25 cm, then slowly in to about 12 cm and hold. ARKit depth, poses and video of the same \
                    scene go into the zip, so the PC can give the close-up ARKit poses. Keep the scene still \
                    until it ends. Skip leaves the pass out.
                    """)
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                do {
                    try CaptureStorage.choose(url)
                    folderName = CaptureStorage.chosenFolderName
                    if let issue = CaptureStorage.checkChosenFolder() {
                        problem = true
                        message = "Cannot save in this folder: \(issue)"
                    } else {
                        problem = false
                        message = "Checked: the app can save in this folder."
                    }
                } catch {
                    problem = true
                    message = "Could not use that folder: \(error.localizedDescription)"
                }
            case .failure(let error):
                problem = true
                message = error.localizedDescription
            }
        }
    }
}

struct SessionList_Previews: PreviewProvider {
    static var previews: some View {
        SessionList()
    }
}
