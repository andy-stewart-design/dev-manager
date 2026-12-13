import SwiftUI

/// Shared layout for the Add Project and Settings forms.
struct ProjectFormSheet<Rows: View, Actions: View>: View {
    let title: LocalizedStringKey
    let isLoading: Bool
    @ViewBuilder let rows: () -> Rows
    @ViewBuilder let actions: () -> Actions

    private let horizontalInset: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.title2)
                .padding(.horizontal, horizontalInset)
                .padding(.top)

            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Reading project metadata")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form { rows() }
                    .formStyle(.grouped)
                    // The grouped form already insets its rows by 20 points.
                    .padding(.horizontal, horizontalInset - 20)
            }

            Divider()
            HStack { actions() }
                .padding(.horizontal, horizontalInset)
                .padding(.vertical)
        }
    }
}
