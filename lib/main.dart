/// Application entrypoint and desktop shell for VramDeck.
///
/// Hosts the persistent hardware telemetry strip, responsive desktop
/// [NavigationRail] / narrow [NavigationBar], the four primary tabs
/// (`Monitor`, `Models`, `Studio`, `Gallery`), and the bottom status footer.
library;

import 'package:flutter/material.dart';

import 'tabs/gallery_tab.dart';
import 'tabs/models_backends_tab.dart';
import 'tabs/monitor_tab.dart';
import 'tabs/studio_tab.dart';
import 'theme.dart';
import 'v3_controller.dart';
import 'widgets/telemetry_strip.dart';

/// Launches the VramDeck Flutter desktop application.
void main() {
  runApp(const VramDeckApp());
}

/// Root [MaterialApp] widget for VramDeck.
class VramDeckApp extends StatelessWidget {
  /// Optional pre-built [ControlPlaneController] for tests or custom embedding.
  final ControlPlaneController? controller;

  /// Creates the root VramDeck application widget.
  const VramDeckApp({super.key, this.controller});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'VramDeck',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      home: ControlPlaneShell(controller: controller),
    );
  }
}

/// Top-level scaffold that owns or binds to a [ControlPlaneController] and
/// renders the persistent telemetry header, navigation shell, and active tab.
class ControlPlaneShell extends StatefulWidget {
  /// External controller to observe; when `null`, the shell instantiates and
  /// starts its own [ControlPlaneController].
  final ControlPlaneController? controller;

  /// Creates the main VramDeck control plane shell.
  const ControlPlaneShell({super.key, this.controller});

  @override
  State<ControlPlaneShell> createState() => _ControlPlaneShellState();
}

class _ControlPlaneShellState extends State<ControlPlaneShell> {
  late final ControlPlaneController _ctrl;
  late final bool _ownsController;

  @override
  void initState() {
    super.initState();
    _ownsController = widget.controller == null;
    _ctrl = widget.controller ?? ControlPlaneController();
    if (_ownsController) {
      _ctrl.startup();
    }
  }

  @override
  void dispose() {
    // Disposing the controller closes client streams and stops the telemetry
    // isolate, while leaving detached llama-swap and ComfyUI servers running.
    if (_ownsController) {
      _ctrl.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _ctrl,
      builder: (context, _) {
        final wide = MediaQuery.sizeOf(context).width >= 880;
        final destinations = [
          const NavigationDestination(
            icon: Icon(Icons.monitor_heart_outlined),
            selectedIcon: Icon(Icons.monitor_heart),
            label: 'Monitor',
          ),
          NavigationDestination(
            icon: const Icon(Icons.hub_outlined),
            selectedIcon: const Icon(Icons.hub),
            label: 'Models (${_ctrl.llamaSwap.currentModels.length})',
          ),
          const NavigationDestination(
            icon: Icon(Icons.auto_awesome_outlined),
            selectedIcon: Icon(Icons.auto_awesome),
            label: 'Studio',
          ),
          const NavigationDestination(
            icon: Icon(Icons.photo_library_outlined),
            selectedIcon: Icon(Icons.photo_library),
            label: 'Gallery',
          ),
        ];

        final pages = [
          MonitorTab(
            history: _ctrl.telemetryHistory,
            hostMetrics: _ctrl.llamaSwap.hostMetrics,
            llmMetrics: _ctrl.llamaSwap.inferenceMetrics,
            llmSlots: _ctrl.llamaSwap.slots,
            comfyProgress: _ctrl.comfyUi.progress,
            promptTpsHistory: _ctrl.promptTpsHistory,
            decodeTpsHistory: _ctrl.decodeTpsHistory,
            cpuHistory: _ctrl.cpuHistory,
            logs: _ctrl.logs,
            loadingModelId: _ctrl.llamaSwap.loadingModelId,
            loadingStartedAt: _ctrl.llamaSwap.loadingStartedAt,
            loadingStage: _ctrl.llamaSwap.loadingStage,
            comfyOnline: _ctrl.comfyUi.currentHealth.online,
            onUnloadComfyUi: _ctrl.unloadComfyUi,
            onRestartComfyUi: _ctrl.restartComfyUi,
            onNotice: _ctrl.setNotice,
          ),
          ModelsBackendsTab(
            llamaSwapHealth: _ctrl.llamaSwap.currentHealth,
            comfyHealth: _ctrl.comfyUi.currentHealth,
            configuredModels: _ctrl.llamaSwap.currentModels,
            llamaSwapRunning: _ctrl.llamaSwap.currentLoadedModels,
            llamaSwapLoadingModel: _ctrl.llamaSwap.loadingModelId,
            llamaSwapStoppingModel: _ctrl.llamaSwap.stoppingModelId,
            llamaSwapLoadingStartedAt: _ctrl.llamaSwap.loadingStartedAt,
            llamaSwapLoadingStage: _ctrl.llamaSwap.loadingStage,
            comfyStats: _ctrl.comfyUi.systemStats,
            yamlPath: _ctrl.config.configPath,
            inventory: _ctrl.inventory,
            scanningInventory: _ctrl.scanningInventory,
            onStartLlamaSwap: _ctrl.startLlamaSwap,
            onRestartLlamaSwap: _ctrl.restartLlamaSwap,
            onUnloadLlamaSwap: _ctrl.unloadLlamaSwap,
            onLoadLlamaSwapModel: _ctrl.loadLlamaSwapModel,
            onStartComfyUi: _ctrl.startComfyUi,
            onRestartComfyUi: _ctrl.restartComfyUi,
            onUnloadComfyUi: _ctrl.unloadComfyUi,
            onRescanInventory: _ctrl.rescanInventory,
            onNotice: _ctrl.setNotice,
            onError: _ctrl.setError,
            onAwaitLlamaSwapHotReload: _ctrl.awaitLlamaSwapHotReload,
          ),
          QuickStudioTab(
            initialSubTab: _ctrl.studioSubTab,
            handoffImagePath: _ctrl.studioHandoffImagePath,
            handoffSeq: _ctrl.studioHandoffSeq,
            configuredModels: _ctrl.llamaSwap.currentModels,
            llamaSwap: _ctrl.llamaSwap,
            comfyUi: _ctrl.comfyUi,
            arbiter: _ctrl.arbiter,
            comfyProgress: _ctrl.comfyUi.progress,
            onNotice: _ctrl.setNotice,
            onError: _ctrl.setError,
            onOpenLogs: () => _ctrl.setTab(0),
            onMediaGenerated: _ctrl.onMediaGenerated,
            onSendToVideoI2v: _ctrl.sendToVideoI2v,
            onSendToImageEdit: _ctrl.sendToImageEdit,
          ),
          GalleryTab(
            refreshToken: _ctrl.galleryRefreshToken,
            onSendToImageEdit: _ctrl.sendToImageEdit,
            onSendToVideoI2v: _ctrl.sendToVideoI2v,
            onNotice: _ctrl.setNotice,
            onError: _ctrl.setError,
          ),
        ];

        final hasArbiterStatus = _ctrl.arbiter.statusDetail.isNotEmpty;
        final hasError = !hasArbiterStatus && _ctrl.lastError.isNotEmpty;
        final footerMsg = hasArbiterStatus
            ? _ctrl.arbiter.statusDetail
            : hasError
                ? _ctrl.lastError
                : _ctrl.notice.isNotEmpty
                    ? _ctrl.notice
                    : 'Detached Control Plane · Closing this window keeps llama-swap (:8080) & ComfyUI (:8188) running';

        return Scaffold(
          body: Column(
            children: [
              PersistentTelemetryStrip(
                telemetry: _ctrl.latestTelemetry,
                gpuOwnerLabel: _ctrl.arbiter.ownerLabel,
                loadingModelId: _ctrl.llamaSwap.loadingModelId,
                loadingStartedAt: _ctrl.llamaSwap.loadingStartedAt,
                loadingStage: _ctrl.llamaSwap.loadingStage,
                llamaSwapOnline: _ctrl.llamaSwap.currentHealth.online,
                comfyOnline: _ctrl.comfyUi.currentHealth.online,
                freeingVram: _ctrl.freeingVram,
                onFreeAllVram: _ctrl.freeAllVram,
                onRefreshAll: _ctrl.refreshAll,
              ),
              Expanded(
                child: Row(
                  children: [
                    if (wide)
                      NavigationRail(
                        backgroundColor: AppColors.panel,
                        selectedIndex: _ctrl.activeTab,
                        onDestinationSelected: _ctrl.setTab,
                        labelType: NavigationRailLabelType.all,
                        destinations: destinations
                            .map((d) => NavigationRailDestination(
                                  icon: d.icon,
                                  selectedIcon: d.selectedIcon,
                                  label: Text(d.label),
                                ))
                            .toList(),
                      ),
                    // IndexedStack preserves active chat history, form inputs,
                    // and scroll offsets when switching between tabs.
                    Expanded(
                      child: IndexedStack(
                        index: _ctrl.activeTab,
                        children: pages,
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
                decoration: BoxDecoration(
                  color: hasError ? AppColors.redBg.withAlpha(110) : AppColors.panel,
                  border: Border(
                    top: BorderSide(color: hasError ? AppColors.red.withAlpha(140) : AppColors.border),
                  ),
                ),
                child: Row(
                  children: [
                    if (hasError) ...[
                      const Icon(Icons.error_outline, size: 15, color: AppColors.red),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: Text(
                        footerMsg,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: hasArbiterStatus
                              ? AppColors.amber
                              : hasError
                                  ? AppColors.red
                                  : (_ctrl.notice.isNotEmpty ? AppColors.green : AppColors.muted),
                          fontWeight: hasError ? FontWeight.w500 : FontWeight.normal,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (hasError && _ctrl.activeTab != 0) ...[
                      const SizedBox(width: 10),
                      InkWell(
                        onTap: () => _ctrl.setTab(0),
                        borderRadius: BorderRadius.circular(4),
                        child: const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          child: Text(
                            'View Logs',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: AppColors.red,
                              fontWeight: FontWeight.w600,
                              decoration: TextDecoration.underline,
                              decorationColor: AppColors.red,
                            ),
                          ),
                        ),
                      ),
                    ],
                    if (hasError) ...[
                      const SizedBox(width: 4),
                      InkWell(
                        onTap: _ctrl.clearError,
                        borderRadius: BorderRadius.circular(4),
                        child: const Padding(
                          padding: EdgeInsets.all(2),
                          child: Icon(Icons.close, size: 14, color: AppColors.red),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          bottomNavigationBar: wide
              ? null
              : NavigationBar(
                  backgroundColor: AppColors.panel,
                  selectedIndex: _ctrl.activeTab,
                  onDestinationSelected: _ctrl.setTab,
                  destinations: destinations,
                ),
        );
      },
    );
  }
}
