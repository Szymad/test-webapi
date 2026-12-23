namespace SaveApi.Services;

internal interface IWordTranslator
{
	Task<string> TranslateToEnglishAsync(string word, CancellationToken cancellationToken);
}
