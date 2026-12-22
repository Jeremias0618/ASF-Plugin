using System;
using System.Collections.Generic;
using System.Composition;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;
using ArchiSteamFarm.Core;
using ArchiSteamFarm.Plugins.Interfaces;
using ArchiSteamFarm.Steam;
using ASFBotSocial.Services;
using SteamKit2;

namespace ASFBotSocial;

[Export(typeof(IPlugin))]
internal sealed class ASFBotSocialPlugin : IBotSteamClient, IBotConnection, IBot {
	[JsonInclude]
	public string Name => nameof(ASFBotSocial);

	[JsonInclude]
	public Version Version => typeof(ASFBotSocialPlugin).Assembly.GetName().Version ?? new Version(1, 0, 0);

	public Task OnLoaded(CancellationToken cancellationToken = default) {
		ASF.ArchiLogger.LogGenericInfo($"{Name} {Version} loaded. IPC prefix: /Api/BotSocial/{{botNames}}/");

		return Task.CompletedTask;
	}

	public Task OnBotInit(Bot bot, CancellationToken cancellationToken = default) => Task.CompletedTask;

	public Task OnBotDestroy(Bot bot, CancellationToken cancellationToken = default) {
		AchievementHandler.Unregister(bot);

		return Task.CompletedTask;
	}

	public Task OnBotLoggedOn(Bot bot, CancellationToken cancellationToken = default) => Task.CompletedTask;

	public Task OnBotDisconnected(Bot bot, EResult reason, CancellationToken cancellationToken = default) {
		AchievementHandler.CancelPending(bot);

		return Task.CompletedTask;
	}

	public Task OnBotSteamCallbacksInit(Bot bot, CallbackManager callbackManager, CancellationToken cancellationToken = default) => Task.CompletedTask;

	public Task<IReadOnlyCollection<ClientMsgHandler>?> OnBotSteamHandlersInit(Bot bot, CancellationToken cancellationToken = default) {
		AchievementHandler handler = new(bot.BotName);
		AchievementHandler.Register(bot, handler);

		return Task.FromResult<IReadOnlyCollection<ClientMsgHandler>?>([handler]);
	}
}
