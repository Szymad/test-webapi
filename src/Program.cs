using Azure.Extensions.AspNetCore.Configuration.Secrets;
using Azure.Identity;
using Azure.Security.KeyVault.Secrets;
using Microsoft.EntityFrameworkCore;
using Microsoft.Data.SqlClient;
using SaveApi.Services;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using OpenTelemetry.Metrics;
using Azure.Monitor.OpenTelemetry.Exporter;

var builder = WebApplication.CreateBuilder(args);
builder.Services.AddApplicationInsightsTelemetry();
builder.Services.AddOpenTelemetry()
    .WithMetrics(metrics =>
    {
        metrics
            .AddMeter("SaveApi.Observability")
            .AddAzureMonitorMetricExporter();
    });
var keyVaultUri = builder.Configuration["KeyVault:Uri"];

SecretClient? secretClient = null;

if (!string.IsNullOrWhiteSpace(keyVaultUri))
{
	if (!Uri.TryCreate(keyVaultUri, UriKind.Absolute, out var keyVaultEndpoint))
	{
		throw new InvalidOperationException("Konfiguracja KeyVault:Uri musi być poprawnym bezwzględnym URI.");
	}

	secretClient = new SecretClient(keyVaultEndpoint, new DefaultAzureCredential());
}


var meter = new Meter("SaveApi.Observability");
var translationDuration = meter.CreateHistogram<double>(
    "translation.duration",
    unit: "ms",
    description: "Time spent translating a word using Azure AI Foundry");

var connectionString = builder.Configuration.GetConnectionString("DefaultConnection")
	?? throw new InvalidOperationException("Brak konfiguracji ConnectionStrings:DefaultConnection.");

builder.Services.AddDbContext<SaveDbContext>(options => options.UseSqlServer(connectionString));
builder.Services.AddSingleton<IWordTranslator, FoundryWordTranslator>();

var app = builder.Build();

await using (var scope = app.Services.CreateAsyncScope())
{
	var db = scope.ServiceProvider.GetRequiredService<SaveDbContext>();

	try
	{
		await db.Database.MigrateAsync();
		app.Logger.LogInformation("Database migrations completed during application startup.");
	}
	catch (Exception exception)
	{
		app.Logger.LogCritical(exception, "Database migrations failed during application startup.");
		throw;
	}
}

app.MapGet("/", () => Results.Ok(new { status = "ok" }));

app.MapGet("/save", async (string? name, SaveDbContext db, ILogger<Program> logger, CancellationToken cancellationToken) =>
{
	if (string.IsNullOrWhiteSpace(name))
	{
		logger.LogWarning("Save request rejected because the name parameter is missing.");
		return Results.BadRequest(new { error = "Parametr 'name' jest wymagany." });
	}

	var entry = new SaveEntry
	{
		Name = name.Trim(),
		CreatedAtUtc = DateTime.UtcNow
	};

	try
	{
		db.SaveEntries.Add(entry);
		await db.SaveChangesAsync(cancellationToken);
	}
	catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
	{
		throw;
	}
	catch (Exception exception)
	{
		logger.LogError(exception, "Failed to save entry with name {Name}.", entry.Name);

		return Results.Problem(
			title: "Nie udało się zapisać wpisu.",
			statusCode: StatusCodes.Status500InternalServerError);
	}

	logger.LogInformation("Saved entry {EntryId} with name {Name}.", entry.Id, entry.Name);
	return Results.Ok(new { id = entry.Id });
});

app.MapGet("/saveTranslated", async (
	string? name,
	IWordTranslator translator,
	SaveDbContext db,
	ILogger<Program> logger,
	CancellationToken cancellationToken) =>
{
	if (string.IsNullOrWhiteSpace(name))
	{
		logger.LogWarning("Translation request rejected because the name parameter is missing.");
		return Results.BadRequest(new { error = "Parametr 'name' jest wymagany." });
	}

	var sourceName = name.Trim();
	if (sourceName.Length > 200)
	{
		logger.LogWarning("Translation request rejected because source word exceeds 200 characters.");
		return Results.BadRequest(new { error = "Parametr 'name' nie może przekraczać 200 znaków." });
	}

	Stopwatch stopwatch = Stopwatch.StartNew();
	string translatedName;
	try
	{
		translatedName = await translator.TranslateToEnglishAsync(sourceName, cancellationToken);
		stopwatch.Stop();
		translationDuration.Record(stopwatch.Elapsed.TotalMilliseconds);
	}
	catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
	{
		throw;
	}
	catch (Exception exception)
	{
		logger.LogError(exception, "Failed to translate word {SourceWord} using Azure AI Foundry.", sourceName);

		return Results.Problem(
			title: "Nie udało się przetłumaczyć wpisu przez Azure AI Foundry.",
			statusCode: StatusCodes.Status503ServiceUnavailable);
	}

	logger.LogInformation("Translated word from {SourceWord} to {TranslatedWord} in {ElapsedMilliseconds} ms.", sourceName, translatedName, stopwatch.ElapsedMilliseconds);

	if (string.IsNullOrWhiteSpace(translatedName) || translatedName.Length > 200)
	{
		logger.LogError("Azure AI Foundry returned an empty translation or one exceeding the database limit.");

		return Results.Problem(
			title: "Azure AI Foundry zwróciło nieprawidłowe tłumaczenie.",
			statusCode: StatusCodes.Status502BadGateway);
	}

	var entry = new SaveEntry
	{
		Name = translatedName,
		CreatedAtUtc = DateTime.UtcNow
	};

	try
	{
		db.SaveEntries.Add(entry);
		await db.SaveChangesAsync(cancellationToken);
	}
	catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
	{
		throw;
	}
	catch (Exception exception)
	{
		logger.LogError(
			exception,
			"Failed to save translated entry from {SourceWord} to {TranslatedWord} due to DB error.",
			sourceName,
			translatedName);

		return Results.Problem(
			title: "Nie udało się zapisać przetłumaczonego wpisu.",
			statusCode: StatusCodes.Status500InternalServerError);
	}

	logger.LogInformation(
		"Translated word from {SourceWord} to {TranslatedWord}; saved entry {EntryId}.",
		sourceName,
		translatedName,
		entry.Id);
	return Results.Ok(new { id = entry.Id, name = entry.Name });
})
	.WithName("SaveTranslated")
	.WithSummary("Translate a word to English using Azure AI Foundry and save it.");

app.MapGet("/health/db", async (SaveDbContext db, ILogger<Program> logger, CancellationToken ct) =>
{
	try
	{
		await db.Database.OpenConnectionAsync(ct);
		await db.Database.CloseConnectionAsync();
		logger.LogInformation("Database health check succeeded.");

		return Results.Ok(new
		{
			version = "1.1",
			database = "connected"
		});
	}
	catch (OperationCanceledException) when (ct.IsCancellationRequested)
	{
		throw;
	}
	catch (SqlException exception)
	{
		var connection = db.Database.GetDbConnection();
		logger.LogError(
			exception,
			"Database health check failed for {DataSource}/{Database}. SQL error {Number}, state {State}, class {Class}, client connection ID {ClientConnectionId}.",
			connection.DataSource,
			connection.Database,
			exception.Number,
			exception.State,
			exception.Class,
			exception.ClientConnectionId);

		return Results.Problem(
			title: "Database unavailable.",
			statusCode: StatusCodes.Status503ServiceUnavailable);
	}
	catch (Exception exception)
	{
		logger.LogError(exception, "Database health check could not open a SQL connection.");

		return Results.Problem(
			title: "Database unavailable.",
			statusCode: StatusCodes.Status503ServiceUnavailable);
	}
});

app.MapGet("/health/keyvault", async (ILogger<Program> logger, CancellationToken ct) =>
{
	if (secretClient is null)
	{
		logger.LogWarning("Key Vault health check failed because Key Vault is not configured.");
		return Results.Problem("Key Vault nie jest skonfigurowany.", statusCode: StatusCodes.Status503ServiceUnavailable);
	}

	try
	{
		var secret = await secretClient.GetSecretAsync(
			"ExternalApiKey",
			cancellationToken: ct);
		var secretFound = !string.IsNullOrEmpty(secret.Value.Value);

		logger.LogInformation(
			"Key Vault health check succeeded; ExternalApiKey found: {SecretFound}.",
			secretFound);

		return Results.Ok(new
		{
			keyVault = "connected",
			secretFound
		});
	}
	catch (OperationCanceledException) when (ct.IsCancellationRequested)
	{
		throw;
	}
	catch (Exception exception)
	{
		logger.LogError(exception, "Key Vault health check failed.");
		return Results.Problem(
			title: "Key Vault unavailable.",
			statusCode: StatusCodes.Status503ServiceUnavailable);
	}
});

app.Run();

sealed class SaveDbContext(DbContextOptions<SaveDbContext> options) : DbContext(options)
{
	public DbSet<SaveEntry> SaveEntries => Set<SaveEntry>();

	protected override void OnModelCreating(ModelBuilder modelBuilder)
	{
		modelBuilder.Entity<SaveEntry>(entity =>
		{
			entity.HasKey(saveEntry => saveEntry.Id);
			entity.Property(saveEntry => saveEntry.Name).HasMaxLength(200).IsRequired();
			entity.Property(saveEntry => saveEntry.CreatedAtUtc).HasColumnType("datetime2");
		});
	}
}

sealed class SaveEntry
{
	public int Id { get; set; }
	public string Name { get; set; } = string.Empty;
	public DateTime CreatedAtUtc { get; set; }
}
