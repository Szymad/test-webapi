using Azure.Core;
using Azure.Identity;
using Microsoft.Extensions.Configuration;
using OpenAI;
using OpenAI.Chat;
using System.ClientModel;

namespace SaveApi.Services;

internal sealed class FoundryWordTranslator(IConfiguration configuration) : IWordTranslator
{
	private readonly DefaultAzureCredential credential = new();
	private readonly Uri endpoint = CreateApiEndpoint(configuration);
	private readonly string modelDeploymentName = GetModelDeploymentName(configuration);

	public async Task<string> TranslateToEnglishAsync(string word, CancellationToken cancellationToken)
	{
		var token = await credential.GetTokenAsync(
			new TokenRequestContext(["https://ai.azure.com/.default"]),
			cancellationToken);
		var chatClient = new ChatClient(
			modelDeploymentName,
			new ApiKeyCredential(token.Token),
			new OpenAIClientOptions { Endpoint = endpoint });

		var completion = await chatClient.CompleteChatAsync(
			[
				new SystemChatMessage("Translate the user's word to English. Return only the translation, with no explanation."),
				new UserChatMessage(word)
			],
			cancellationToken: cancellationToken);

		return completion.Value.Content.FirstOrDefault()?.Text?.Trim() ?? string.Empty;
	}

	private static Uri CreateApiEndpoint(IConfiguration configuration)
	{
		var responsesEndpoint = configuration["Foundry:ResponsesEndpoint"];

		if (!Uri.TryCreate(responsesEndpoint, UriKind.Absolute, out var endpoint) ||
			endpoint.Scheme != Uri.UriSchemeHttps)
		{
			throw new InvalidOperationException(
				"Foundry:ResponsesEndpoint musi być poprawnym bezwzględnym adresem HTTPS.");
		}

		var endpointPath = endpoint.AbsolutePath.TrimEnd('/');
		if (endpointPath.EndsWith("/responses", StringComparison.OrdinalIgnoreCase))
		{
			endpointPath = endpointPath[..^"/responses".Length];
		}

		if (!endpointPath.EndsWith("/openai/v1", StringComparison.OrdinalIgnoreCase))
		{
			throw new InvalidOperationException(
				"Foundry:ResponsesEndpoint musi wskazywać na endpoint /openai/v1 albo /openai/v1/responses.");
		}

		return new UriBuilder(endpoint)
		{
			Path = endpointPath,
			Query = string.Empty,
			Fragment = string.Empty
		}.Uri;
	}

	private static string GetModelDeploymentName(IConfiguration configuration)
	{
		var modelDeploymentName = configuration["Foundry:ModelDeploymentName"];
		if (string.IsNullOrWhiteSpace(modelDeploymentName))
		{
			throw new InvalidOperationException("Brak konfiguracji Foundry:ModelDeploymentName.");
		}

		return modelDeploymentName;
	}
}
