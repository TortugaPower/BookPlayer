//
//  ImportCoordinator.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 10/9/21.
//  Copyright © 2021 BookPlayer LLC. All rights reserved.
//

import UIKit

class ImportCoordinator: Coordinator {
  let importManager: ImportManager
  let flow: BPCoordinatorPresentationFlow

  init(
    flow: BPCoordinatorPresentationFlow,
    importManager: ImportManager
  ) {
    self.flow = flow
    self.importManager = importManager
  }

  func start() {
    let viewModel = ImportViewModel(importManager: self.importManager)
    viewModel.onTransition = { routes in
      switch routes {
      case .dismiss:
        self.flow.finishPresentation(animated: true)
      case .dismissAndImport:
        // Taken now: the closing screen's Cancel can no longer discard these files, and files
        // arriving while it closes wait for the next import. Captured apart from `self`: the
        // coordinator can be released with its screen
        let operation = self.importManager.prepareOperation()
        let importManager = self.importManager
        self.flow.finishPresentation(animated: true) {
          if let operation {
            importManager.operationPublisher.send(operation)
          }
        }
      }
    }
    let vc = ImportViewController.instantiate(from: .Main)
    vc.viewModel = viewModel
    flow.startPresentation(vc, animated: true)
    /// ✕ is the only way to discard: a swipe down closed the sheet as Cancel and deleted the files,
    /// and it lands on the sheet when it comes up just as the player is being swiped away
    flow.navigationController.isModalInPresentation = true
  }
}
